## M3 + M22 verification: Nim language convention.
##
## Tests against the in-tree fixture at
## ``reprobuild-examples/nim/binary/`` for the positive path. For the
## negative cases (no executable, wrong language, missing source file)
## we materialise tiny scratch projects under the test's temp directory
## so each case is hermetic.
##
## **M22 additions**: emit-fragment coverage against
## ``reprobuild-examples/nim/library-with-tests/`` asserts that the
## convention emits a non-default ``test`` target with one ``nim c -r``
## verification action per discovered ``tests/test_*.nim`` file, each
## paired with a chained ``fs.stamp`` companion.
##
## Coverage:
##   * ``recognize`` returns true for the canonical fixture
##   * ``recognize`` returns false when:
##       - ``uses:`` doesn't include ``nim`` (e.g. ``rust >=1.0``)
##       - the declared ``executable``'s ``src/<name>.nim`` is missing
##       - no executable is declared
##   * ``emitFragment`` against the canonical fixture produces a graph
##     with exactly one Phase 1 ``nim c --compileOnly`` action, at least
##     one Phase 2 ``gcc -c -o`` action with a depfile, exactly one
##     Phase 3 ``gcc -o <exe>`` link action, and the deps wired up so
##     Phase 2 → Phase 1, Phase 3 → all Phase 2.
##
## The fragment test depends on ``nim`` being on PATH because the
## convention's Phase 1 invocation runs eagerly at emit time
## (``Standard-Provider-Implementation.milestones.org §M3, Option 1``).
## We assert ``recognize`` first, which short-circuits to ``false`` if
## ``nim`` is missing — so a sandbox without Nim simply skips the
## fragment assertions instead of failing them.

import std/[json, os, sequtils, strutils, times, unittest]
import repro_test_support/reasoned_skip
import repro_test_support

import repro_core
import repro_provider_runtime
import repro_project_dsl
import repro_standard_provider/convention
import repro_standard_provider/conventions/nim as nim_convention

let
  ## ``parentDir`` four times from
  ## ``libs/repro_standard_provider/tests/test_nim_convention.nim``
  ## lands at the ``reprobuild/`` repo root. The fixture lives in the
  ## sibling ``reprobuild-examples`` checkout under ``D:/metacraft/``,
  ## so we take one more parent.
  ReprobuildRoot = currentSourcePath.parentDir.parentDir.parentDir.parentDir
  MetacraftRoot = workspaceRootForRepo(ReprobuildRoot)
  FixtureRoot = MetacraftRoot / "reprobuild-examples" / "nim" / "binary"
  FixtureEntry = "nim_binary_example"
  TestFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "nim" / "library-with-tests"

proc dummyRequest(projectRoot: string): ProviderGraphRequest =
  ProviderGraphRequest(
    kind: prkGraphInvocation,
    providerArtifactId: "test-provider",
    entryPointId: "standardProvider.root",
    entryPointBodyHash: "test-body-hash",
    reason: girExplicitUserRequest,
    arguments: projectRoot,
    namespace: "project")

proc inlineArgvOf(action: BuildActionDef): seq[string] =
  for arg in action.call.arguments:
    if arg.name == "argv":
      if arg.encodedValue.len == 0:
        return @[]
      return arg.encodedValue.split("\x1f")
  @[]

suite "nim convention M3":

  test "recognize: positive — canonical fixture":
    let conv = nim_convention.nimConvention()
    check conv.name == "nim"
    if not fileExists(FixtureRoot / "reprobuild.nim"):
      checkpoint "fixture missing — looked at " & FixtureRoot
      fail()
    let request = dummyRequest(FixtureRoot)
    check conv.recognize(FixtureRoot, request)

  test "recognize: negative — uses lists rust instead of nim":
    let scratch = getTempDir() / "test_nim_convention_rust_neg"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package fakeRustExample:\n" &
      "  uses:\n" &
      "    \"rust >=1.0\"\n" &
      "\n" &
      "  executable fake_rust\n")
    writeFile(scratch / "src" / "fake_rust.nim",
      "echo \"unused\"\n")
    defer:
      removeDir(scratch)
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    check not conv.recognize(scratch, request)

  test "recognize: negative — declared executable has no source file":
    let scratch = getTempDir() / "test_nim_convention_missing_source"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package missingSourceExample:\n" &
      "  uses:\n" &
      "    \"nim >=2.2\"\n" &
      "\n" &
      "  executable ghost_binary\n")
    # NO src/ghost_binary.nim AND no *.nimble file. recognize must
    # fall through to checking the src tree and find nothing.
    defer:
      removeDir(scratch)
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    check not conv.recognize(scratch, request)

  test "recognize: negative — no member declarations":
    let scratch = getTempDir() / "test_nim_convention_metadata_only"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch)
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package metadataOnlyExample:\n" &
      "  uses:\n" &
      "    \"nim >=2.2\"\n")
    # No executable / library declared — the package is pure metadata.
    defer:
      removeDir(scratch)
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    check not conv.recognize(scratch, request)

  test "emitFragment: three-phase graph against canonical fixture":
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(FixtureRoot)
    require conv.recognize(FixtureRoot, request)
    let fragment = conv.emitFragment(FixtureRoot, request)

    var phase1Actions: seq[BuildActionDef] = @[]
    var phase2Actions: seq[BuildActionDef] = @[]
    var phase3Actions: seq[BuildActionDef] = @[]
    for node in fragment.nodes:
      if node.kind != gnkAction:
        continue
      let action = decodeBuildActionPayload(toBytes(node.payload))
      let argv = inlineArgvOf(action)
      if argv.len == 0:
        continue
      if action.id.startsWith("nim-c-compileonly-"):
        phase1Actions.add(action)
      elif action.id.startsWith("gcc-compile-"):
        phase2Actions.add(action)
      elif action.id.startsWith("gcc-link-"):
        phase3Actions.add(action)

    # Phase 1: exactly one nim-c-compileonly action whose argv has the
    # convention's hard-coded skip-config / compile-only / no-linking
    # toggles.
    check phase1Actions.len == 1
    let phase1 = phase1Actions[0]
    let phase1Argv = inlineArgvOf(phase1)
    check phase1Argv.len >= 6
    check phase1Argv[1] == "c"
    check "--compileOnly" in phase1Argv
    check "--noLinking" in phase1Argv
    check "--skipParentCfg" in phase1Argv
    check "--skipUserCfg" in phase1Argv
    check "--mm:orc" in phase1Argv
    check phase1Argv[^1].endsWith(FixtureEntry & ".nim")

    # Phase 2: at least one gcc-compile action; each carries a depfile,
    # explicit -c, an -o pair, and declares the phase-1 id in its deps.
    check phase2Actions.len >= 1
    for action in phase2Actions:
      let argv = inlineArgvOf(action)
      check "-c" in argv
      check "-o" in argv
      check "-MD" in argv
      check "-MF" in argv
      check action.depfile.len > 0
      check action.dependencyPolicy.kind == bdpMakeDepfile
      check phase1.id in action.deps

    # Phase 3: exactly one link action; depends on every phase-2 id;
    # argv carries -o <binary> and the binary path ends with the entry
    # name (with .exe on Windows).
    check phase3Actions.len == 1
    let phase3 = phase3Actions[0]
    let phase3Argv = inlineArgvOf(phase3)
    check "-o" in phase3Argv
    let phase2Ids = block:
      var ids: seq[string] = @[]
      for a in phase2Actions: ids.add(a.id)
      ids
    for id in phase2Ids:
      check id in phase3.deps
    let outputBinary = phase3.outputs[^1]
    when defined(windows):
      check outputBinary.endsWith(FixtureEntry & ".exe")
    else:
      check outputBinary.endsWith(FixtureEntry)

  # --- M22: test discovery -------------------------------------------------

  test "emitFragment M22: library-with-tests emits a non-default test target":
    # The library-with-tests fixture ships exactly one
    # ``tests/test_greet.nim`` file. The Nim convention's M22 surface
    # walks ``tests/`` for ``test_*.nim`` files and emits a non-default
    # ``test`` target with a (nim c -r, fs.stamp) pair per file. The
    # default target still builds the library only — tests are opt-in
    # via ``repro build .#test``.
    let conv = nim_convention.nimConvention()
    if not fileExists(TestFixtureRoot / "reprobuild.nim"):
      checkpoint "fixture missing — looked at " & TestFixtureRoot
      fail()
    let request = dummyRequest(TestFixtureRoot)
    require conv.recognize(TestFixtureRoot, request)
    let fragment = conv.emitFragment(TestFixtureRoot, request)

    var testRunActions: seq[BuildActionDef] = @[]
    var testStampActions: seq[BuildActionDef] = @[]
    for node in fragment.nodes:
      if node.kind != gnkAction:
        continue
      let action = decodeBuildActionPayload(toBytes(node.payload))
      if action.id.startsWith("nim-test-run-"):
        testRunActions.add(action)
      elif action.id.startsWith("nim-test-stamp-"):
        testStampActions.add(action)

    check testRunActions.len == 1
    check testStampActions.len == 1
    let runAction = testRunActions[0]
    let runArgv = inlineArgvOf(runAction)
    # The run action's argv must invoke nim with ``c -r`` and the test
    # file as the final positional. ``--path:src`` exposes the library
    # source root to the test's imports.
    check runArgv.len >= 4
    check runArgv[1] == "c"
    check "-r" in runArgv
    check "--hints:off" in runArgv
    check "--warnings:off" in runArgv
    var sawPathFlag = false
    for arg in runArgv:
      if arg.startsWith("--path:") and arg.endsWith("src"):
        sawPathFlag = true
        break
    check sawPathFlag
    check runArgv[^1].endsWith("test_greet.nim")
    check runAction.outputs.len == 0
    check runAction.pool == "compile"

    # Stamp action: depends on the run; its output is the convention's
    # canonical stamp path under ``<scratch>/tests/``.
    let stampAction = testStampActions[0]
    check runAction.id in stampAction.deps
    check stampAction.outputs.len == 1
    let stampPath = stampAction.outputs[0].replace('\\', '/')
    check stampPath.endsWith("/tests/test_greet.stamp")
    check ".repro/build" in stampPath

  test "emitFragment M22: nim/binary has no test actions":
    # Inverse cohort: the nim/binary fixture has no ``tests/`` directory
    # so the convention must not emit a ``test`` target nor any
    # ``nim-test-*`` actions.
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(FixtureRoot)
    require conv.recognize(FixtureRoot, request)
    let fragment = conv.emitFragment(FixtureRoot, request)
    for node in fragment.nodes:
      if node.kind != gnkAction:
        continue
      let action = decodeBuildActionPayload(toBytes(node.payload))
      check not action.id.startsWith("nim-test-run-")
      check not action.id.startsWith("nim-test-stamp-")

# ---------------------------------------------------------------------------
# Mode 3 ``depends_on`` engine-consumption suite.
#
# These tests pin the convention's response to the workspace-dep registry:
#   * the converted ``mode3-pilot`` fixture produces an executable link
#     action whose ``inputs``/``deps``/argv reference the dep library's
#     archive (the action graph carries the cross-package edge);
#   * a cycle in a hand-rolled scratch fixture is rejected with a clear
#     diagnostic;
#   * an ``depends_on <pkg>: <missing>`` referencing a non-declared
#     package is rejected with a clear diagnostic;
#   * single-package fixtures (no ``depends_on``) are unaffected.
# ---------------------------------------------------------------------------

let
  ## ``nim/mode3-pilot`` carries the canonical two-package shape: one
  ## library package (``mode3PilotGreet``), one executable package
  ## (``mode3PilotHello``), and a scanner-emitted ``depends_on`` edge.
  Mode3PilotRoot =
    MetacraftRoot / "reprobuild-examples" / "nim" / "mode3-pilot"

proc actionByPrefix(fragment: GraphFragment; prefix: string):
    seq[BuildActionDef] =
  for node in fragment.nodes:
    if node.kind != gnkAction:
      continue
    let action = decodeBuildActionPayload(toBytes(node.payload))
    if action.id.startsWith(prefix):
      result.add(action)

suite "nim convention Mode 3 depends_on":

  test "emitFragment: mode3-pilot wires hello -> greet via dep library":
    let conv = nim_convention.nimConvention()
    if not fileExists(Mode3PilotRoot / "repro.nim"):
      checkpoint "fixture missing — looked at " & Mode3PilotRoot
      fail()
    let request = dummyRequest(Mode3PilotRoot)
    require conv.recognize(Mode3PilotRoot, request)
    let fragment = conv.emitFragment(Mode3PilotRoot, request)

    # The convention emits one ``ar`` archive action for the greet
    # library and one ``gcc -o hello.exe`` link action for the
    # executable. The hello link must declare both an ``inputs`` entry
    # for the archive and a ``deps`` entry for the archive's action id.
    var greetArchive: BuildActionDef
    var greetFound = false
    for action in actionByPrefix(fragment, "ar-archive-greet-"):
      greetArchive = action
      greetFound = true
      break
    check greetFound
    check greetArchive.outputs.len == 1
    let archivePath = greetArchive.outputs[0]
    check archivePath.replace('\\', '/').endsWith("libgreet.a")

    var helloLink: BuildActionDef
    var helloFound = false
    for action in actionByPrefix(fragment, "gcc-link-hello-"):
      helloLink = action
      helloFound = true
      break
    check helloFound

    # Build-sequencing: hello's link depends on greet's ar action id.
    check greetArchive.id in helloLink.deps
    # Link-input wiring: archive is declared as an input of the link.
    check archivePath in helloLink.inputs
    # Argv wiring: the archive appears as a positional on the link argv.
    let helloArgv = inlineArgvOf(helloLink)
    check archivePath in helloArgv

  test "emitFragment: cycle in depends_on is rejected":
    let scratch = getTempDir() / "test_nim_convention_cycle"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "src" / "alpha.nim", "## alpha library\n")
    writeFile(scratch / "src" / "beta.nim", "## beta library\n")
    writeFile(scratch / "repro.nim",
      "import repro_project_dsl\n" &
      "package alphaPkg:\n" &
      "  uses:\n" &
      "    \"nim >=2.2 <3.0\"\n" &
      "  library alpha\n" &
      "\n" &
      "package betaPkg:\n" &
      "  uses:\n" &
      "    \"nim >=2.2 <3.0\"\n" &
      "  library beta\n" &
      "\n" &
      "depends_on alphaPkg: betaPkg\n" &
      "depends_on betaPkg: alphaPkg\n")
    defer:
      removeDir(scratch)
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    require conv.recognize(scratch, request)
    var raised = false
    var message = ""
    try:
      discard conv.emitFragment(scratch, request)
    except ValueError as err:
      raised = true
      message = err.msg
    check raised
    check "cycle" in message.toLowerAscii()

  test "emitFragment: depends_on referencing undeclared package is rejected":
    let scratch = getTempDir() / "test_nim_convention_undeclared"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "src" / "hello.nim",
      "echo \"hello from undeclared-test\"\n")
    writeFile(scratch / "repro.nim",
      "import repro_project_dsl\n" &
      "package undeclaredHello:\n" &
      "  uses:\n" &
      "    \"nim >=2.2 <3.0\"\n" &
      "  executable hello:\n" &
      "    discard\n" &
      "\n" &
      "depends_on undeclaredHello: nonexistentPackage\n")
    defer:
      removeDir(scratch)
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    require conv.recognize(scratch, request)
    var raised = false
    var message = ""
    try:
      discard conv.emitFragment(scratch, request)
    except ValueError as err:
      raised = true
      message = err.msg
    check raised
    check "nonexistentPackage" in message

  test "emitFragment: nim/binary unaffected by Mode 3 wiring":
    # Regression check: a single-package fixture with NO ``depends_on``
    # at all must still emit the same link-action shape (no extra
    # archive inputs, no extra dep edges between targets).
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(FixtureRoot)
    require conv.recognize(FixtureRoot, request)
    let fragment = conv.emitFragment(FixtureRoot, request)
    var phase3: BuildActionDef
    var found = false
    for action in actionByPrefix(fragment, "gcc-link-"):
      phase3 = action
      found = true
      break
    check found
    # No archive inputs (the fixture declares no library).
    for input in phase3.inputs:
      check not input.endsWith(".a")
      check not input.endsWith(".so")
      check not input.endsWith(".dylib")

# ---------------------------------------------------------------------------
# Cross-language (Mode 3 mixed-workspace) emit-fragment suite.
#
# Pins the Nim convention's response when a single ``repro.nim`` declares
# packages from multiple toolchains:
#   * The Nim convention claims the WHOLE workspace because it's
#     registered first AND at least one package declares ``uses: nim``.
#   * Only ``uses: nim`` packages contribute to the Nim three-phase
#     pipeline; ``uses: gcc`` / ``uses: clang`` packages route through
#     the embedded C/C++ archive helper inside the same fragment.
#   * The Nim entrypoint's Phase 1 ``nim c`` argv carries
#     ``--passC:-I<dep-include>`` per upstream C package.
#   * The Nim entrypoint's Phase 3 link argv carries the C archive path
#     as a trailing positional, its inputs include the archive path,
#     and its deps include the archive action's id.
#   * The schema-by-convention archive path matches what
#     ``c_cpp_direct`` would emit if it had ownership instead, so a
#     downstream user who graduates a project from mixed to pure C/C++
#     observes no archive path change.
# ---------------------------------------------------------------------------

let
  MixedFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "mixed" / "nim-uses-cpp-lib"

suite "nim convention cross-language (Mode 3 mixed workspace)":

  test "extractPackageUses: separates Nim and gcc packages by uses token":
    let source = """
import repro_project_dsl

package mathlib:
  uses:
    "gcc >=11"
  library mathlib

package nimapp:
  uses:
    "nim >=2.2 <3.0"
  executable nimapp:
    discard
"""
    let entries = nim_convention.extractPackageUses(source)
    check entries.len == 2
    var mathlibTokens: seq[string] = @[]
    var nimappTokens: seq[string] = @[]
    for entry in entries:
      if entry.package == "mathlib":
        mathlibTokens = entry.tokens
      elif entry.package == "nimapp":
        nimappTokens = entry.tokens
    check "gcc" in mathlibTokens
    check "nim" notin mathlibTokens
    check "nim" in nimappTokens
    check "gcc" notin nimappTokens

  test "emitFragment: mixed fixture wires Nim app -> C archive end-to-end":
    let conv = nim_convention.nimConvention()
    if not fileExists(MixedFixtureRoot / "repro.nim"):
      checkpoint "fixture missing — looked at " & MixedFixtureRoot
      fail()
    elif not conv.recognize(MixedFixtureRoot, dummyRequest(MixedFixtureRoot)):
      # Missing nim/gcc on PATH — the convention's recognize check
      # short-circuits to false. Skip the assertions instead of failing
      # the test in a stripped-down sandbox.
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let request = dummyRequest(MixedFixtureRoot)
      let fragment = conv.emitFragment(MixedFixtureRoot, request)

      # The convention must emit (a) the C archive action for the
      # mathlib package and (b) the Nim Phase 3 link action for the
      # nimapp package. Both live in the same fragment so file-path
      # dep inference can wire them together.
      var mathlibArchive: BuildActionDef
      var sawArchive = false
      for action in actionByPrefix(fragment, "nim-xlang-ccpp-archive-mathlib"):
        mathlibArchive = action
        sawArchive = true
        break
      check sawArchive
      check mathlibArchive.outputs.len == 1
      let archivePath = mathlibArchive.outputs[0]
      check archivePath.replace('\\', '/').endsWith("libmathlib.a")

      # The archive path schema must match what c_cpp_direct would
      # emit for a same-named library member:
      # ``.repro/build/mathlib/libmathlib.a``. This is the schema the
      # cross-convention story relies on so downstream users can
      # graduate to pure C/C++ without an archive-path migration.
      let normalised = archivePath.replace('\\', '/')
      check normalised.endsWith(".repro/build/mathlib/libmathlib.a")

      # Per-source compile action exists for the C source.
      var sawCCompile = false
      for action in actionByPrefix(fragment, "nim-xlang-ccpp-compile-mathlib-"):
        sawCCompile = true
        break
      check sawCCompile

      # The Nim Phase 1 action's argv carries --passC:-I<mathlib-include>.
      var nimPhase1: BuildActionDef
      var sawPhase1 = false
      for action in actionByPrefix(fragment, "nim-c-compileonly-nimapp-"):
        nimPhase1 = action
        sawPhase1 = true
        break
      check sawPhase1
      let phase1Argv = inlineArgvOf(nimPhase1)
      var sawPassCInclude = false
      for token in phase1Argv:
        let normTok = token.replace('\\', '/')
        if normTok.startsWith("--passC:-I") and
            normTok.endsWith("mathlib/include"):
          sawPassCInclude = true
          break
      check sawPassCInclude

      # The Nim Phase 3 link action's argv carries the C archive as a
      # trailing positional, inputs include the archive, deps include
      # the archive action's id.
      var nimLink: BuildActionDef
      var sawLink = false
      for action in actionByPrefix(fragment, "gcc-link-nimapp-"):
        nimLink = action
        sawLink = true
        break
      check sawLink
      let linkArgv = inlineArgvOf(nimLink)
      check archivePath in linkArgv
      check archivePath in nimLink.inputs
      check mathlibArchive.id in nimLink.deps

  test "emitFragment: pure-Nim fixture does NOT emit any cross-language archive":
    # Regression: a single-language Nim project must not trigger the
    # C/C++ emit path, otherwise the unit-test count for nim/binary
    # diverges from the baseline.
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(FixtureRoot)
    require conv.recognize(FixtureRoot, request)
    let fragment = conv.emitFragment(FixtureRoot, request)
    for action in actionByPrefix(fragment, "nim-xlang-ccpp-"):
      checkpoint "unexpected cross-language action: " & action.id
      fail()

# ---------------------------------------------------------------------------
# Reverse cross-language (C/C++ binary uses Nim library) emit-fragment suite.
#
# Pins the Nim convention's response when a single ``repro.nim`` declares
# a Nim ``library`` package AND a C/C++ ``executable`` package with a
# ``depends_on cppExe: nimLibPkg`` edge:
#   * The Nim convention claims the WHOLE workspace because it's
#     registered first AND at least one package declares ``uses: nim``.
#   * The Nim ``library`` is built with ``--noMain`` (the cConsumable
#     toggle) so the resulting archive's ``main`` symbol doesn't collide
#     with the C++ binary's own ``main()`` at link time.
#   * The C/C++ executable's per-source compile + terminal link actions
#     are emitted in-line, with the Nim archive path threaded as a
#     trailing positional on the link argv, added to ``inputs``, and
#     the archive action's id added to ``deps``.
# ---------------------------------------------------------------------------

let
  ReverseMixedFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "mixed" / "cpp-uses-nim-lib"

suite "nim convention cross-language reverse (Mode 3 mixed workspace, C++ -> Nim)":

  test "emitFragment: mixed fixture wires C++ exec -> Nim archive end-to-end":
    let conv = nim_convention.nimConvention()
    if not fileExists(ReverseMixedFixtureRoot / "repro.nim"):
      checkpoint "fixture missing — looked at " & ReverseMixedFixtureRoot
      fail()
    elif not conv.recognize(ReverseMixedFixtureRoot,
        dummyRequest(ReverseMixedFixtureRoot)):
      # Missing nim/g++ on PATH — the convention's recognize check
      # short-circuits to false. Skip the assertions instead of failing
      # the test in a stripped-down sandbox.
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let request = dummyRequest(ReverseMixedFixtureRoot)
      let fragment = conv.emitFragment(ReverseMixedFixtureRoot, request)

      # (a) The Nim library's Phase 3 ``ar`` archive action must exist
      #     under the standard ``ar-archive-addlib-static`` id.
      var nimArchive: BuildActionDef
      var sawArchive = false
      for action in actionByPrefix(fragment, "ar-archive-addlib"):
        nimArchive = action
        sawArchive = true
        break
      check sawArchive
      check nimArchive.outputs.len == 1
      let archivePath = nimArchive.outputs[0]
      check archivePath.replace('\\', '/').endsWith(
        ".repro/build/addlib/libaddlib.a")

      # (b) The Nim library's Phase 1 must carry ``--noMain``. Without
      #     this, the archive contains a duplicate ``main()`` symbol
      #     that would collide with the C++ binary's own ``main()`` at
      #     link time. This is the load-bearing fingerprint flip for
      #     reverse-direction cross-language consumption.
      var nimPhase1: BuildActionDef
      var sawPhase1 = false
      for action in actionByPrefix(fragment, "nim-c-compileonly-addlib-"):
        nimPhase1 = action
        sawPhase1 = true
        break
      check sawPhase1
      let phase1Argv = inlineArgvOf(nimPhase1)
      check "--noMain" in phase1Argv

      # (c) The C++ executable's per-source compile action exists under
      #     the ``nim-xlang-ccpp-exec-compile-`` discriminator (NOT the
      #     library-direction ``nim-xlang-ccpp-compile-`` prefix used
      #     for C/C++ libraries the Nim convention emits archives for).
      var sawCppCompile = false
      var cppCompile: BuildActionDef
      for action in actionByPrefix(fragment, "nim-xlang-ccpp-exec-compile-cppapp-"):
        cppCompile = action
        sawCppCompile = true
        break
      check sawCppCompile

      # (d) The C++ executable's terminal link action exists, its argv
      #     contains the Nim archive path as a trailing positional, its
      #     inputs contain the Nim archive path, and its deps contain
      #     the archive action's id. Same wiring shape as the same-
      #     direction Nim->C path, just routed the other way.
      var cppLink: BuildActionDef
      var sawLink = false
      for action in actionByPrefix(fragment, "nim-xlang-ccpp-exec-link-cppapp"):
        cppLink = action
        sawLink = true
        break
      check sawLink
      let linkArgv = inlineArgvOf(cppLink)
      check archivePath in linkArgv
      check archivePath in cppLink.inputs
      check nimArchive.id in cppLink.deps

      # (e) Build sequencing: the C++ link depends on the compile of its
      #     own source AND on the Nim archive. Both compile and archive
      #     must precede the link in the action-graph ordering.
      check cppCompile.id in cppLink.deps

      # (f) The C++ binary output path matches the schema
      #     ``.repro/build/<member>/<member>[.exe]`` — same schema the
      #     c_cpp_direct convention emits for pure-C/C++ executables.
      check cppLink.outputs.len == 1
      let binaryPath = cppLink.outputs[0]
      let normBinary = binaryPath.replace('\\', '/')
      check (normBinary.endsWith(".repro/build/cppapp/cppapp.exe") or
             normBinary.endsWith(".repro/build/cppapp/cppapp"))

  test "emitFragment: pure-Nim fixture does NOT emit any cross-language exec":
    # Regression: a single-language Nim project must not trigger the
    # C/C++ EXECUTABLE emit path either. Pairs with the existing
    # "no library archive" regression above.
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(FixtureRoot)
    require conv.recognize(FixtureRoot, request)
    let fragment = conv.emitFragment(FixtureRoot, request)
    for action in actionByPrefix(fragment, "nim-xlang-ccpp-exec-"):
      checkpoint "unexpected reverse cross-language action: " & action.id
      fail()

  test "emitFragment: forward fixture does NOT trigger reverse-direction emit":
    # When the workspace declares a Nim binary + C/C++ library
    # (mixed/nim-uses-cpp-lib), the C/C++ EXECUTABLE emit must stay
    # silent — only the C/C++ LIBRARY archive path fires. This pins the
    # partition between the two directions so a forward fixture
    # doesn't accidentally emit reverse-direction actions.
    let conv = nim_convention.nimConvention()
    if not fileExists(MixedFixtureRoot / "repro.nim"):
      skip("fixture missing: reprobuild-examples/mixed/nim-uses-cpp-lib")
    elif not conv.recognize(MixedFixtureRoot, dummyRequest(MixedFixtureRoot)):
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let request = dummyRequest(MixedFixtureRoot)
      let fragment = conv.emitFragment(MixedFixtureRoot, request)
      for action in actionByPrefix(fragment, "nim-xlang-ccpp-exec-"):
        checkpoint "forward fixture spuriously emitted reverse action: " &
          action.id
        fail()

# ---------------------------------------------------------------------------
# M35 Cross-language Nim <-> Rust (Mode 3 mixed-workspace) emit-fragment suite.
#
# Pins the Nim convention's response when a single ``repro.nim`` declares
# a Nim package AND a Rust package with a depends_on edge:
#
#   Forward — ``mixed/nim-uses-rust-lib/``:
#     The Nim convention emits ``rustc --crate-type=staticlib`` for the
#     Rust library, lands the archive at the canonical schema, and
#     threads it (plus Rust runtime libs) onto the Nim entrypoint's
#     Phase 3 gcc link argv as a trailing positional.
#
#   Reverse — ``mixed/rust-uses-nim-lib/``:
#     The Nim convention marks the Nim library cConsumable so Phase 1
#     emits ``--noMain`` (the Rust binary has its own entry point), then
#     emits ``rustc --crate-type=bin`` for the Rust executable with
#     ``-L native=<dir>`` ``-l static=<libname>`` so the Rust binary's
#     link picks up the Nim archive. On Windows, ``--target
#     x86_64-pc-windows-gnu`` is forced so rustc routes through the
#     gcc-mingw linker (Nim archive uses MinGW gcc-compiled obj files).
# ---------------------------------------------------------------------------

let
  RustForwardMixedFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "mixed" / "nim-uses-rust-lib"
  RustReverseMixedFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "mixed" / "rust-uses-nim-lib"

proc rustcOnPathForM35(): bool =
  ## Probe rustc — the Nim convention's ``recognize`` only checks Nim,
  ## but the M35 mixed-workspace ``emitFragment`` invokes ``findExe("rustc")``
  ## eagerly to construct the rustc argv. Without this gate the missing
  ## toolchain becomes a hard ``ValueError`` instead of a clean skip.
  ## Mirrors the same helper in ``test_rust_direct_convention.nim``.
  if findExe("rustc").len > 0:
    return true
  when defined(windows):
    let rustupStableBin =
      "D:/metacraft-dev-deps/rustup/toolchains/stable-x86_64-pc-windows-msvc/bin"
    let candidate = rustupStableBin / "rustc.exe"
    if fileExists(candidate):
      putEnv("PATH", rustupStableBin & ";" & getEnv("PATH"))
      return findExe("rustc").len > 0
  false

suite "nim convention M35 cross-language forward (Nim -> Rust)":

  test "emitFragment: forward fixture emits Rust staticlib + Nim link picks it up":
    let conv = nim_convention.nimConvention()
    if not fileExists(RustForwardMixedFixtureRoot / "repro.nim"):
      checkpoint "fixture missing — looked at " & RustForwardMixedFixtureRoot
      fail()
    elif not rustcOnPathForM35():
      skip("rustc not on PATH")
    elif not conv.recognize(RustForwardMixedFixtureRoot,
        dummyRequest(RustForwardMixedFixtureRoot)):
      # Missing nim on PATH — skip cleanly.
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let request = dummyRequest(RustForwardMixedFixtureRoot)
      let fragment = conv.emitFragment(RustForwardMixedFixtureRoot, request)

      # (a) The Rust library's staticlib emit action exists under the
      #     M35 ``nim-xlang-rust-lib-link-`` discriminator. Output lands
      #     at the canonical archive path.
      var rustArchive: BuildActionDef
      var sawRustArchive = false
      for action in actionByPrefix(fragment, "nim-xlang-rust-lib-link-addlib"):
        rustArchive = action
        sawRustArchive = true
        break
      check sawRustArchive
      check rustArchive.outputs.len == 1
      let archivePath = rustArchive.outputs[0]
      check archivePath.replace('\\', '/').endsWith(
        ".repro/build/addlib/libaddlib.a")

      # (b) The rustc argv carries --crate-type=staticlib AND -C panic=abort
      #     (load-bearing for no_std FFI staticlibs on this host).
      let rustcArgv = inlineArgvOf(rustArchive)
      var sawStaticlib = false
      var sawPanicAbort = false
      for i, token in rustcArgv:
        if token == "--crate-type" and i + 1 < rustcArgv.len and
            rustcArgv[i + 1] == "staticlib":
          sawStaticlib = true
        if token == "-C" and i + 1 < rustcArgv.len and
            rustcArgv[i + 1] == "panic=abort":
          sawPanicAbort = true
      check sawStaticlib
      check sawPanicAbort

      # (c) The Nim entrypoint's Phase 3 link action picks up the Rust
      #     archive as a trailing positional + the Rust runtime libs.
      var nimLink: BuildActionDef
      var sawNimLink = false
      for action in actionByPrefix(fragment, "gcc-link-nimapp-"):
        nimLink = action
        sawNimLink = true
        break
      check sawNimLink
      let linkArgv = inlineArgvOf(nimLink)
      check archivePath in linkArgv
      check archivePath in nimLink.inputs
      check rustArchive.id in nimLink.deps

      # (d) The Nim link argv carries the platform-specific Rust runtime
      #     libs. On Windows MinGW that's -lws2_32 -lbcrypt etc.; on
      #     POSIX it's -lpthread -ldl -lm.
      when defined(windows):
        var sawWs232 = false
        var sawBcrypt = false
        for token in linkArgv:
          if token == "-lws2_32": sawWs232 = true
          if token == "-lbcrypt": sawBcrypt = true
        check sawWs232
        check sawBcrypt
      else:
        var sawPthread = false
        var sawDl = false
        var sawM = false
        for token in linkArgv:
          if token == "-lpthread": sawPthread = true
          if token == "-ldl": sawDl = true
          if token == "-lm": sawM = true
        check sawPthread
        check sawDl
        check sawM

  test "emitFragment: forward fixture does NOT trigger reverse-direction Rust emit":
    # Regression: a forward-direction fixture (Nim binary consumes a
    # Rust library) must not emit ANY ``nim-xlang-rust-exec-link-`` action
    # — only the library-direction emit fires.
    let conv = nim_convention.nimConvention()
    if not fileExists(RustForwardMixedFixtureRoot / "repro.nim"):
      skip("fixture missing: reprobuild-examples/mixed/nim-uses-rust-lib")
    elif not rustcOnPathForM35():
      skip("rustc not on PATH")
    elif not conv.recognize(RustForwardMixedFixtureRoot,
        dummyRequest(RustForwardMixedFixtureRoot)):
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let request = dummyRequest(RustForwardMixedFixtureRoot)
      let fragment = conv.emitFragment(RustForwardMixedFixtureRoot, request)
      for action in actionByPrefix(fragment, "nim-xlang-rust-exec-"):
        checkpoint "forward fixture spuriously emitted reverse Rust action: " &
          action.id
        fail()

  test "emitFragment: pure-Nim fixture does NOT emit any cross-language Rust action":
    # Regression: a single-language Nim project must not trigger any
    # M35 Rust cross-language emit path.
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(FixtureRoot)
    require conv.recognize(FixtureRoot, request)
    let fragment = conv.emitFragment(FixtureRoot, request)
    for action in actionByPrefix(fragment, "nim-xlang-rust-"):
      checkpoint "unexpected M35 Rust cross-language action: " & action.id
      fail()

suite "nim convention M35 cross-language reverse (Rust -> Nim)":

  test "emitFragment: reverse fixture wires Rust exec -> Nim archive end-to-end":
    let conv = nim_convention.nimConvention()
    if not fileExists(RustReverseMixedFixtureRoot / "repro.nim"):
      checkpoint "fixture missing — looked at " & RustReverseMixedFixtureRoot
      fail()
    elif not rustcOnPathForM35():
      skip("rustc not on PATH")
    elif not conv.recognize(RustReverseMixedFixtureRoot,
        dummyRequest(RustReverseMixedFixtureRoot)):
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let request = dummyRequest(RustReverseMixedFixtureRoot)
      let fragment = conv.emitFragment(RustReverseMixedFixtureRoot, request)

      # (a) The Nim library's Phase 3 ``ar`` archive action exists.
      var nimArchive: BuildActionDef
      var sawArchive = false
      for action in actionByPrefix(fragment, "ar-archive-nimaddlib"):
        nimArchive = action
        sawArchive = true
        break
      check sawArchive
      check nimArchive.outputs.len == 1
      let archivePath = nimArchive.outputs[0]
      check archivePath.replace('\\', '/').endsWith(
        ".repro/build/nimaddlib/libnimaddlib.a")

      # (b) The Nim library's Phase 1 carries ``--noMain`` (driven by
      #     the cConsumable flag derived from depends_on rustapp:
      #     nimaddlib). Without it, the archive's ``main`` symbol
      #     collides with the Rust binary's own entry point at link time.
      var nimPhase1: BuildActionDef
      var sawPhase1 = false
      for action in actionByPrefix(fragment, "nim-c-compileonly-nimaddlib-"):
        nimPhase1 = action
        sawPhase1 = true
        break
      check sawPhase1
      let phase1Argv = inlineArgvOf(nimPhase1)
      check "--noMain" in phase1Argv

      # (c) The Rust executable's link action exists under the
      #     ``nim-xlang-rust-exec-link-`` discriminator.
      var rustLink: BuildActionDef
      var sawRustLink = false
      for action in actionByPrefix(fragment, "nim-xlang-rust-exec-link-rustapp"):
        rustLink = action
        sawRustLink = true
        break
      check sawRustLink

      # (d) The Rust link argv carries -L native=<dir> + -l
      #     static=nimaddlib so rustc/ld resolves the Nim symbols.
      let rustArgv = inlineArgvOf(rustLink)
      var sawLNative = false
      var sawLStatic = false
      for i, token in rustArgv:
        if token == "-L" and i + 1 < rustArgv.len and
            rustArgv[i + 1].startsWith("native="):
          sawLNative = true
        if token == "-l" and i + 1 < rustArgv.len and
            rustArgv[i + 1] == "static=nimaddlib":
          sawLStatic = true
      check sawLNative
      check sawLStatic

      # (e) Build sequencing: the Rust link depends on the Nim archive
      #     action AND includes the archive in its inputs (cache
      #     invalidation).
      check nimArchive.id in rustLink.deps
      check archivePath in rustLink.inputs

      # (f) On Windows the rustc argv carries --target
      #     x86_64-pc-windows-gnu so rustc routes through the gcc-mingw
      #     linker. The MinGW gcc-compiled Nim archive references
      #     MinGW-specific runtime symbols (__mingw_printf,
      #     __emutls_get_address) that MSVC link.exe cannot resolve.
      when defined(windows):
        var sawGnuTarget = false
        for i, token in rustArgv:
          if token == "--target" and i + 1 < rustArgv.len and
              rustArgv[i + 1] == "x86_64-pc-windows-gnu":
            sawGnuTarget = true
        check sawGnuTarget

  test "emitFragment: pure-Nim fixture does NOT emit any cross-language Rust exec action":
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(FixtureRoot)
    require conv.recognize(FixtureRoot, request)
    let fragment = conv.emitFragment(FixtureRoot, request)
    for action in actionByPrefix(fragment, "nim-xlang-rust-exec-"):
      checkpoint "unexpected M35 reverse Rust cross-language action: " &
        action.id
      fail()

  test "emitFragment: reverse fixture does NOT trigger forward-direction Rust lib emit":
    # Regression: the reverse fixture has a Nim library + Rust executable;
    # no Rust library is declared, so the forward-direction Rust staticlib
    # emit must stay silent.
    let conv = nim_convention.nimConvention()
    if not fileExists(RustReverseMixedFixtureRoot / "repro.nim"):
      skip("fixture missing: reprobuild-examples/mixed/rust-uses-nim-lib")
    elif not rustcOnPathForM35():
      skip("rustc not on PATH")
    elif not conv.recognize(RustReverseMixedFixtureRoot,
        dummyRequest(RustReverseMixedFixtureRoot)):
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let request = dummyRequest(RustReverseMixedFixtureRoot)
      let fragment = conv.emitFragment(RustReverseMixedFixtureRoot, request)
      for action in actionByPrefix(fragment, "nim-xlang-rust-lib-"):
        checkpoint "reverse fixture spuriously emitted forward Rust action: " &
          action.id
        fail()

# --- Phase 1 output ownership: a {.compile.} pragma's C source ----------

proc writeCompilePragmaProject(scratch, packageName, member: string;
                               isLibrary: bool) =
  ## A scratch project whose entry module pulls in ``src/helper.c``
  ## through a ``{.compile("helper.c", "<flags>").}`` pragma. Nim lists
  ## that file as a ``compile`` entry of its manifest even though it is a
  ## user source outside the nimcache.
  if dirExists(scratch):
    removeDir(scratch)
  createDir(scratch / "src")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package " & packageName & ":\n" &
    "  uses:\n" &
    "    \"nim >=2.2 <3.0\"\n" &
    "\n" &
    (if isLibrary: "  library " & member & "\n"
     else: "  executable " & member & ":\n    discard\n"))
  writeFile(scratch / (member & ".nimble"),
    "version = \"0.1.0\"\nauthor = \"t\"\ndescription = \"t\"\n" &
    "license = \"MIT\"\nsrcDir = \"src\"\n" &
    (if isLibrary: "" else: "bin = @[\"" & member & "\"]\n") &
    "requires \"nim >= 2.2.0\"\n")
  writeFile(scratch / "src" / "helper.c",
    "int helper_value(void) { return HELPER_VALUE; }\n")
  writeFile(scratch / "src" / (member & ".nim"),
    "{.compile(\"helper.c\", \"-DHELPER_VALUE=42\").}\n" &
    "proc helperValue(): cint {.importc: \"helper_value\".}\n" &
    (if isLibrary: "proc answer*(): int = int(helperValue())\n"
     else: "echo helperValue()\n"))

proc slashPath(path: string): string =
  ## ``path`` with ``.``/``..`` folded and ``/`` separators, so the
  ## comparisons below hold on Windows too.
  os.normalizedPath(path).replace('\\', '/')

template checkCompilePragmaSourceIsNotAPhase1Output(scratch, member: string) =
  let conv = nim_convention.nimConvention()
  let request = dummyRequest(scratch)
  require conv.recognize(scratch, request)
  let fragment = conv.emitFragment(scratch, request)
  let helper = slashPath(scratch / "src" / "helper.c")
  var phase1: seq[BuildActionDef] = @[]
  var helperCompile: seq[BuildActionDef] = @[]
  for node in fragment.nodes:
    if node.kind != gnkAction:
      continue
    let action = decodeBuildActionPayload(toBytes(node.payload))
    if action.id.startsWith("nim-c-compileonly-"):
      phase1.add(action)
    elif action.id.startsWith("gcc-compile-") and
        slashPath(action.inputs[0]) == helper:
      helperCompile.add(action)
  require phase1.len == 1
  # The pragma's source reached Phase 2 as a compile entry of its own.
  require helperCompile.len == 1
  let nimcacheRoot = slashPath(scratch / ".repro" / "build" / member /
    "nimcache")
  for output in phase1[0].outputs:
    let o = slashPath(output)
    checkpoint("Phase 1 output: " & o)
    # Every Phase 1 output is the nimcache or lies under it. A user source
    # declared as an output would be owned by the action, so restoring
    # Phase 1 from cache could overwrite an edit to it.
    check o != helper
    check o == nimcacheRoot or o.startsWith(nimcacheRoot & "/")
  # The pragma's source is an input of Phase 1 (Nim reads it) and of its
  # own Phase 2 compile.
  var phase1Inputs: seq[string] = @[]
  for input in phase1[0].inputs:
    phase1Inputs.add(slashPath(input))
  check helper in phase1Inputs
  check helperCompile[0].outputs.len == 1
  check slashPath(helperCompile[0].outputs[0]) != helper

suite "nim convention Phase 1 output ownership":
  ## Regression test for reprobuild-pm
  ## ``issues/2026-11-16-nim-phase-1-declares-compile-pragma-c-sources-as-outputs.md``:
  ## Phase 1 declared the ``cFile`` of EVERY manifest ``compile`` entry as
  ## its output, including a ``{.compile.}`` pragma's source under ``src/``.
  ## Governing text: ``Nim.md`` §"Phase 1 — Nim → C transpile". Runs the
  ## production ``emitFragment`` (the eager ``nim c --compileOnly`` included);
  ## nothing is mocked.

  test "executable: a {.compile.} pragma's C source is a Phase 1 input, not an output":
    if findExe("nim").len == 0:
      # ``skip`` only marks the test; the ``else`` keeps the body from
      # running and failing on the missing compiler.
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      # Symlinks resolved: Nim names the pragma's source by the real path
      # of the module holding the pragma (macOS ``$TMPDIR`` is a symlink).
      let scratch = expandFilename(getTempDir()) /
        "test_nim_convention_compile_pragma_exe"
      writeCompilePragmaProject(scratch, "compilePragmaExe",
        "pragma_exe", isLibrary = false)
      defer:
        removeDir(scratch)
      checkCompilePragmaSourceIsNotAPhase1Output(scratch, "pragma_exe")

  test "library: a {.compile.} pragma's C source is a Phase 1 input, not an output":
    if findExe("nim").len == 0:
      # ``skip`` only marks the test; the ``else`` keeps the body from
      # running and failing on the missing compiler.
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      # Symlinks resolved: Nim names the pragma's source by the real path
      # of the module holding the pragma (macOS ``$TMPDIR`` is a symlink).
      let scratch = expandFilename(getTempDir()) /
        "test_nim_convention_compile_pragma_lib"
      writeCompilePragmaProject(scratch, "compilePragmaLib",
        "pragma_lib", isLibrary = true)
      defer:
        removeDir(scratch)
      checkCompilePragmaSourceIsNotAPhase1Output(scratch, "pragma_lib")

# --- Phase 2 object naming: same-named {.compile.} pragma sources -------

proc writeSameNamedPragmaSourcesProject(scratch, packageName, member: string;
                                        isLibrary: bool) =
  ## A scratch project whose entry module compiles ``src/a/util.c`` and
  ## ``src/b/util.c`` through two ``{.compile.}`` pragmas (the second with
  ## a flag), and compiles ``src/b/util.c`` a second time, without the
  ## flag, into an object the pragma names itself. Three ``compile``
  ## entries of the manifest therefore share the C file name ``util.c``;
  ## Nim records a distinct object for each.
  if dirExists(scratch):
    removeDir(scratch)
  createDir(scratch / "src" / "a")
  createDir(scratch / "src" / "b")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package " & packageName & ":\n" &
    "  uses:\n" &
    "    \"nim >=2.2 <3.0\"\n" &
    "\n" &
    (if isLibrary: "  library " & member & "\n"
     else: "  executable " & member & ":\n    discard\n"))
  writeFile(scratch / (member & ".nimble"),
    "version = \"0.1.0\"\nauthor = \"t\"\ndescription = \"t\"\n" &
    "license = \"MIT\"\nsrcDir = \"src\"\n" &
    (if isLibrary: "" else: "bin = @[\"" & member & "\"]\n") &
    "requires \"nim >= 2.2.0\"\n")
  writeFile(scratch / "src" / "a" / "util.c",
    "int util_a(void) { return 1; }\n")
  writeFile(scratch / "src" / "b" / "util.c",
    "#ifdef UTIL_ALT\nint util_b_alt(void) { return 4; }\n" &
    "#else\nint util_b(void) { return 2; }\n#endif\n")
  writeFile(scratch / "src" / (member & ".nim"),
    "{.compile: \"a/util.c\".}\n" &
    "{.compile(\"b/util.c\", \"-DUTIL_ALT\").}\n" &
    "{.compile: (\"b/util.c\", \"alt_$1.o\").}\n" &
    "proc utilA(): cint {.importc: \"util_a\".}\n" &
    "proc utilB(): cint {.importc: \"util_b\".}\n" &
    "proc utilBAlt(): cint {.importc: \"util_b_alt\".}\n" &
    (if isLibrary:
       "proc total*(): int = int(utilA() + utilB() + utilBAlt())\n"
     else: "echo utilA() + utilB() + utilBAlt()\n"))

proc writeExecutableProject(scratch, packageName, member: string;
                            files: openArray[(string, string)]) =
  ## A scratch executable project; ``files`` are paths under ``src/``
  ## and their contents.
  if dirExists(scratch):
    removeDir(scratch)
  createDir(scratch / "src")
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package " & packageName & ":\n" &
    "  uses:\n" &
    "    \"nim >=2.2 <3.0\"\n" &
    "\n" &
    "  executable " & member & ":\n    discard\n")
  writeFile(scratch / (member & ".nimble"),
    "version = \"0.1.0\"\nauthor = \"t\"\ndescription = \"t\"\n" &
    "license = \"MIT\"\nsrcDir = \"src\"\n" &
    "bin = @[\"" & member & "\"]\n" &
    "requires \"nim >= 2.2.0\"\n")
  for (relPath, content) in files:
    createDir(parentDir(scratch / "src" / relPath))
    writeFile(scratch / "src" / relPath, content)

template checkSameNamedPragmaSourcesGetDistinctObjects(scratch: string) =
  let conv = nim_convention.nimConvention()
  let request = dummyRequest(scratch)
  require conv.recognize(scratch, request)
  let fragment = conv.emitFragment(scratch, request)
  let utilA = slashPath(scratch / "src" / "a" / "util.c")
  let utilB = slashPath(scratch / "src" / "b" / "util.c")
  var ids: seq[string] = @[]
  var objects: seq[string] = @[]
  var depfiles: seq[string] = @[]
  var utilCompiles: seq[BuildActionDef] = @[]
  var finalStep: seq[BuildActionDef] = @[]
  for node in fragment.nodes:
    if node.kind != gnkAction:
      continue
    let action = decodeBuildActionPayload(toBytes(node.payload))
    if action.id.startsWith("gcc-compile-"):
      require action.outputs.len == 1
      checkpoint("Phase 2 action " & action.id & " -> " & action.outputs[0])
      # No two Phase 2 actions share an id, an object or a depfile.
      check action.id notin ids
      check slashPath(action.outputs[0]) notin objects
      check slashPath(action.depfile) notin depfiles
      ids.add(action.id)
      objects.add(slashPath(action.outputs[0]))
      depfiles.add(slashPath(action.depfile))
      if slashPath(action.inputs[0]) in [utilA, utilB]:
        utilCompiles.add(action)
    elif action.id.startsWith("gcc-link-") or
        action.id.startsWith("ar-archive-"):
      finalStep.add(action)
  # One Phase 2 action per ``compile`` entry: ``a/util.c`` once and
  # ``b/util.c`` twice (once per recorded command).
  require utilCompiles.len == 3
  var utilACount = 0
  var utilBCount = 0
  for action in utilCompiles:
    if slashPath(action.inputs[0]) == utilA: inc utilACount
    else: inc utilBCount
    # Each action writes the object its own argv names, and compiles the
    # source it declares as its input.
    let argv = inlineArgvOf(action)
    let oAt = argv.find("-o")
    require oAt >= 0 and oAt + 1 < argv.len
    check slashPath(argv[oAt + 1]) == slashPath(action.outputs[0])
    check slashPath(argv[^1]) == slashPath(action.inputs[0])
    # Each object keeps the flags of its own entry: the pragma's
    # ``-DUTIL_ALT`` goes to the object Nim named, not to the object the
    # other pragma for ``b/util.c`` names itself.
    # Nim's mangling of a pragma source's path into an object name
    # differs between Nim versions (``@ma@sutil.c.o``, or a letter-shifted
    # spelling of it), so the entries are told apart by what the pragmas
    # fix: the flag, and the object name the third pragma gives itself.
    let objName = extractFilename(action.outputs[0])
    if objName == "alt_util.c.o":
      check slashPath(action.inputs[0]) == utilB
      check "-DUTIL_ALT" notin argv
    elif slashPath(action.inputs[0]) == utilB:
      check "-DUTIL_ALT" in argv
    else:
      check "-DUTIL_ALT" notin argv
    check objName.endsWith(".o")
  check utilACount == 1
  check utilBCount == 2
  # The link (or archive) step consumes every one of the three objects,
  # each exactly once.
  require finalStep.len >= 1
  for step in finalStep:
    var stepInputs: seq[string] = @[]
    for input in step.inputs:
      stepInputs.add(slashPath(input))
    let stepArgv = inlineArgvOf(step)
    for action in utilCompiles:
      check stepInputs.count(slashPath(action.outputs[0])) == 1
      check stepArgv.count(action.outputs[0]) == 1

suite "nim convention Phase 2 object naming":
  ## Protects the property that every ``compile`` entry of the nimcache
  ## manifest gets its own Phase 2 action id, object and depfile, also
  ## when two entries name C files with the same file name.
  ## Governing text: ``Nim.md`` §"Phase 2 — Per-`.c` compile". Regression
  ## test for reprobuild-pm
  ## ``issues/2026-11-18-nim-phase-2-names-objects-by-c-file-basename-so-same-named-pragma-sources-collide.md``:
  ## Phase 2 named the object after the C file's name, so ``a/util.c`` and
  ## ``b/util.c`` both compiled to ``obj/<entry>/util.c.o`` under one
  ## action id. Runs the production ``emitFragment`` (the eager
  ## ``nim c --compileOnly`` included); nothing is mocked.

  test "executable: same-named {.compile.} sources get distinct Phase 2 objects and ids":
    if findExe("nim").len == 0:
      # ``skip`` only marks the test; the ``else`` keeps the body from
      # running and failing on the missing compiler.
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let scratch = expandFilename(getTempDir()) /
        "test_nim_convention_same_named_pragma_exe"
      writeSameNamedPragmaSourcesProject(scratch, "sameNamedPragmaExe",
        "same_named_exe", isLibrary = false)
      defer:
        removeDir(scratch)
      checkSameNamedPragmaSourcesGetDistinctObjects(scratch)

  test "library: same-named {.compile.} sources get distinct Phase 2 objects and ids":
    if findExe("nim").len == 0:
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      let scratch = expandFilename(getTempDir()) /
        "test_nim_convention_same_named_pragma_lib"
      writeSameNamedPragmaSourcesProject(scratch, "sameNamedPragmaLib",
        "same_named_lib", isLibrary = true)
      defer:
        removeDir(scratch)
      checkSameNamedPragmaSourcesGetDistinctObjects(scratch)

  test "a compile entry repeated exactly is one Phase 2 action":
    if findExe("nim").len == 0:
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      # Two modules each carry a pragma for the same ``shared.c``. Nim
      # lists the file twice, with one command and one object.
      let scratch = expandFilename(getTempDir()) /
        "test_nim_convention_repeated_pragma"
      writeExecutableProject(scratch, "repeatedPragma", "repeated_exe", {
        "shared.c": "int shared_value(void) { return 7; }\n",
        "other.nim":
          "{.compile: \"shared.c\".}\n" &
          "proc sharedValue*(): cint {.importc: \"shared_value\".}\n",
        "repeated_exe.nim":
          "import other\n" &
          "{.compile: \"shared.c\".}\n" &
          "echo sharedValue()\n"})
      defer:
        removeDir(scratch)
      let conv = nim_convention.nimConvention()
      let request = dummyRequest(scratch)
      require conv.recognize(scratch, request)
      let fragment = conv.emitFragment(scratch, request)
      let shared = slashPath(scratch / "src" / "shared.c")
      var sharedCompiles: seq[BuildActionDef] = @[]
      var links: seq[BuildActionDef] = @[]
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        if action.id.startsWith("gcc-compile-") and
            slashPath(action.inputs[0]) == shared:
          sharedCompiles.add(action)
        elif action.id.startsWith("gcc-link-"):
          links.add(action)
      require sharedCompiles.len == 1
      require links.len == 1
      # The link names the one object once, as an input and on its argv.
      let obj = sharedCompiles[0].outputs[0]
      check links[0].inputs.count(obj) == 1
      check inlineArgvOf(links[0]).count(obj) == 1

  test "two different compile entries recording one object are rejected":
    if findExe("nim").len == 0:
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      # Both pragmas name the object themselves, and give it one name.
      # Nim's own build would write one object over the other.
      let scratch = expandFilename(getTempDir()) /
        "test_nim_convention_conflicting_pragma_objects"
      writeExecutableProject(scratch, "conflictingObjects", "conflict_exe", {
        "a/util.c": "int util_a(void) { return 1; }\n",
        "b/util.c": "int util_b(void) { return 2; }\n",
        "conflict_exe.nim":
          "{.compile: (\"a/util.c\", \"same.o\").}\n" &
          "{.compile: (\"b/util.c\", \"same.o\").}\n" &
          "proc utilA(): cint {.importc: \"util_a\".}\n" &
          "proc utilB(): cint {.importc: \"util_b\".}\n" &
          "echo utilA() + utilB()\n"})
      defer:
        removeDir(scratch)
      let conv = nim_convention.nimConvention()
      let request = dummyRequest(scratch)
      require conv.recognize(scratch, request)
      var message = ""
      try:
        discard conv.emitFragment(scratch, request)
      except ValueError as err:
        message = err.msg
      checkpoint("emit error: " & message)
      # The error names the shared object and both sources.
      check "record the same object, same.o" in message
      check message.replace('\\', '/').contains("src/a/util.c")
      check message.replace('\\', '/').contains("src/b/util.c")

  test "object names an action id cannot tell apart still get distinct ids":
    if findExe("nim").len == 0:
      skip("nim not on PATH — nim convention recognize() returns false")
    else:
      # Nim records ``@ma@sutil.c.o`` for ``a/util.c`` and
      # ``@ma_sutil.c.o`` for ``a_sutil.c``. An action id spells ``@`` as
      # ``_``, so the readable ids of the two would be equal.
      let scratch = expandFilename(getTempDir()) /
        "test_nim_convention_close_object_names"
      writeExecutableProject(scratch, "closeObjectNames", "close_exe", {
        "a/util.c": "int util_a(void) { return 1; }\n",
        "a_sutil.c": "int util_b(void) { return 2; }\n",
        "close_exe.nim":
          "{.compile: \"a/util.c\".}\n" &
          "{.compile: \"a_sutil.c\".}\n" &
          "proc utilA(): cint {.importc: \"util_a\".}\n" &
          "proc utilB(): cint {.importc: \"util_b\".}\n" &
          "echo utilA() + utilB()\n"})
      defer:
        removeDir(scratch)
      let conv = nim_convention.nimConvention()
      let request = dummyRequest(scratch)
      require conv.recognize(scratch, request)
      let fragment = conv.emitFragment(scratch, request)
      var ids: seq[string] = @[]
      var objectNames: seq[string] = @[]
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        if action.id.startsWith("gcc-compile-"):
          checkpoint("Phase 2 action " & action.id & " -> " &
            action.outputs[0])
          check action.id notin ids
          ids.add(action.id)
          objectNames.add(extractFilename(action.outputs[0]))
      # Two objects, for ``a/util.c`` and ``a_sutil.c``, whose names
      # differ only in ``@`` against ``_``.
      var pragmaObjects: seq[string] = @[]
      for name in objectNames:
        if not name.endsWith(".nim.c.o"):
          pragmaObjects.add(name)
      require pragmaObjects.len == 2
      check pragmaObjects[0] != pragmaObjects[1]
      check pragmaObjects[0].replace('@', '_') ==
        pragmaObjects[1].replace('@', '_')
      # An id no other object name contends for keeps its readable form:
      # the object name without ``.o``, ``@`` spelled ``_``.
      for name in objectNames:
        if name.endsWith(".nim.c.o"):
          check ("gcc-compile-close_exe-" &
            name[0 .. ^3].replace('@', '_')) in ids

# ---------------------------------------------------------------------------
# Emit-cache key covers the project's Nim config files.
#
# Phase 1 runs ``nim c`` with ``--skipParentCfg --skipUserCfg`` but not
# ``--skipProjCfg``, so Nim reads the config files beside the entry source
# (``nim.cfg``, ``<entry>.nim.cfg``, ``config.nims``, ``<entry>.nims``).
# Flags set there (``--passC``, ``--threads``, a sanitizer) reach the per-file
# C compile commands Nim records, and Phase 2 runs those commands verbatim
# (Nim.md §"Phase 2 — Per-`.c` compile"). The M18 emit cache must therefore
# miss when such a file is added, edited or removed; otherwise Phase 2 runs
# with stale flags. The ``.nimble`` is in the key too (Nim.md
# §"Cross-module ordering").
#
# Adversarial origin: reprobuild-pm
# issues/2026-11-16-nim-emit-cache-ignores-project-nim-config-files.md.
# No mocks: the scratch project goes through the real convention and the real
# ``nim`` on PATH.
# ---------------------------------------------------------------------------

proc phase2Argvs(fragment: GraphFragment): seq[seq[string]] =
  for action in actionByPrefix(fragment, "gcc-compile-"):
    result.add(inlineArgvOf(action))

proc anyArgvCarries(argvs: seq[seq[string]]; token: string): bool =
  for argv in argvs:
    for arg in argv:
      if token in arg:
        return true
  false

proc primeEmitCache(conv: LanguageConvention; scratch: string;
                    request: ProviderGraphRequest) =
  ## The first emit of a fresh project is never stored for reuse: its run
  ## reads paths that changed moments before (the scratch project, the
  ## ``.repro/build`` directories the convention has just created) and that
  ## no earlier run stamped, so a change time from a coarse clock cannot
  ## show the run read their current state (Nim.md §"Cross-module
  ## ordering"). It records what the run read, and the next emit stamps
  ## those paths before its run and stores its result. A test that needs a
  ## stored result calls this first.
  ##
  ## A run is stored only when the io monitor watched it, so this also
  ## requires the graph-built shim (``useGraphBuiltMonitorShim``). Without
  ## it the case would fail as an emit-cache miss and look like a convention
  ## defect.
  ## Naming it is also what makes this test's execute edge depend on
  ## ``reprobuild.test_fixtures.monitor_shim``.
  useGraphBuiltMonitorShim(ReprobuildRoot)
  discard conv.emitFragment(scratch, request)

suite "nim convention emit cache: project config files":

  test "editing a project config file re-runs Phase 1 and reaches Phase 2":
    let scratch = getTempDir() / "test_nim_convention_project_cfg"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    defer:
      removeDir(scratch)
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package cfgProbe:\n" &
      "  uses:\n" &
      "    \"nim >=2.2\"\n" &
      "\n" &
      "  executable cfg_probe:\n" &
      "    discard\n")
    writeFile(scratch / "cfg_probe.nimble",
      "version = \"0.1.0\"\nbin = @[\"cfg_probe\"]\nsrcDir = \"src\"\n")
    writeFile(scratch / "src" / "cfg_probe.nim", "echo \"cfg probe\"\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      let first = phase2Argvs(conv.emitFragment(scratch, request))
      require first.len >= 1
      check not anyArgvCarries(first, "REPRO_CFG_SENTINEL")

      # config.nims beside the entry: the flag must reach Phase 2.
      writeFile(scratch / "src" / "config.nims",
        "switch(\"passC\", \"-DREPRO_CFG_SENTINEL_NIMS=1\")\n")
      let fragment2 = conv.emitFragment(scratch, request)
      let second = phase2Argvs(fragment2)
      checkpoint "phase-2 argv after adding src/config.nims: " & $second
      check anyArgvCarries(second, "REPRO_CFG_SENTINEL_NIMS")
      # The recorded Phase 1 action declares the config file too, so the
      # engine's own fingerprint of that action moves with it.
      let phase1 = actionByPrefix(fragment2, "nim-c-compileonly-")
      require phase1.len == 1
      check (scratch / "src" / "config.nims") in phase1[0].inputs

      # Edit config.nims in place: the file stays present, so only a key
      # on its content can notice.
      writeFile(scratch / "src" / "config.nims",
        "switch(\"passC\", \"-DREPRO_CFG_SENTINEL_EDITED=1\")\n")
      let edited = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after editing src/config.nims: " & $edited
      check anyArgvCarries(edited, "REPRO_CFG_SENTINEL_EDITED")
      check not anyArgvCarries(edited, "REPRO_CFG_SENTINEL_NIMS")

      # nim.cfg beside the entry.
      writeFile(scratch / "src" / "nim.cfg",
        "passC = \"-DREPRO_CFG_SENTINEL_CFG=1\"\n")
      let third = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after adding src/nim.cfg: " & $third
      check anyArgvCarries(third, "REPRO_CFG_SENTINEL_CFG")

      # Removing a config file must miss as well.
      removeFile(scratch / "src" / "config.nims")
      let fourth = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after removing src/config.nims: " & $fourth
      check not anyArgvCarries(fourth, "REPRO_CFG_SENTINEL_EDITED")
      check anyArgvCarries(fourth, "REPRO_CFG_SENTINEL_CFG")

  test "the .nimble file is part of the emit-cache key":
    let scratch = getTempDir() / "test_nim_convention_nimble_key"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    defer:
      removeDir(scratch)
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package nimbleKey:\n" &
      "  uses:\n" &
      "    \"nim >=2.2\"\n" &
      "\n" &
      "  executable nimble_key:\n" &
      "    discard\n")
    writeFile(scratch / "nimble_key.nimble", "version = \"0.1.0\"\n")
    writeFile(scratch / "src" / "nimble_key.nim", "echo \"nimble key\"\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      primeEmitCache(conv, scratch, request)
      discard conv.emitFragment(scratch, request)
      let sidecar = scratch
      var before = ""
      for f in walkDirRec(sidecar):
        if f.endsWith("nim-c-compileonly.repro-emit-fingerprint"):
          before = readFile(f)
      require before.len > 0
      writeFile(scratch / "nimble_key.nimble", "version = \"0.2.0\"\n")
      let fragment = conv.emitFragment(scratch, request)
      var after = ""
      for f in walkDirRec(sidecar):
        if f.endsWith("nim-c-compileonly.repro-emit-fingerprint"):
          after = readFile(f)
      check after.len > 0
      check after != before
      let phase1 = actionByPrefix(fragment, "nim-c-compileonly-")
      require phase1.len == 1
      check (scratch / "nimble_key.nimble") in phase1[0].inputs

# ---------------------------------------------------------------------------
# Emit-cache reuse is checked against the files Nim reports reading.
#
# The emit-cache key lists files the provider can name before Nim runs: the
# ``src/`` trees, the project config files, the ``.nimble``. Nim reads more
# than that: a file a ``config.nims`` includes, a module outside ``src/``, a
# module reached through ``--path``. Nim records every such file, with its
# SHA-1, in the manifest's ``depfiles`` array (it fills the array only when
# ``nimBetterRun`` is defined, which Phase 1 therefore passes). A cached
# manifest is reused only while each of those files still has the recorded
# hash; otherwise Phase 2 would run stale compile commands (Nim.md
# §"Cross-module ordering"). The same files are declared inputs of the
# recorded Phase 1 action (Nim.md §"Phase 1 — Nim → C transpile").
#
# Adversarial origin: reprobuild-pm issues/2026-11-18-nim-emit-cache-key-
# omits-config-nims-reads-and-required-packages.md.
# No mocks: each scratch project goes through the real convention and the
# real ``nim`` on PATH.
# ---------------------------------------------------------------------------

proc writeDepProbeProject(scratch, packageName, member: string) =
  if dirExists(scratch):
    removeDir(scratch)
  createDir(scratch)
  writeFile(scratch / "reprobuild.nim",
    "import repro_project_dsl\n" &
    "package " & packageName & ":\n" &
    "  uses:\n" &
    "    \"nim >=2.2\"\n" &
    "\n" &
    "  executable " & member & ":\n" &
    "    discard\n")

proc declaresInput(action: BuildActionDef; path: string): bool =
  ## Whether ``action`` declares ``path`` as an input under any spelling.
  ## Nim resolves symlinks before it records a path, and the temporary
  ## directory is reached through a symlink on some hosts (macOS).
  for input in action.inputs:
    if fileExists(input) and fileExists(path) and sameFile(input, path):
      return true
  false

proc nimcacheFiles(scratch, name: string): seq[string] =
  ## Files under a ``nimcache`` directory below ``scratch`` whose name is
  ## exactly ``name``. A suffix match is not enough: some Nim builds write
  ## further JSON files beside the manifest (``macro_sourcemap_<entry>.json``
  ## in Nim 2.3.1), and those must not be taken for it.
  for f in walkDirRec(scratch):
    if extractFilename(f) == name and "nimcache" in f:
      result.add(f)

proc manifestWriteTimes(scratch, member: string): seq[string] =
  ## ``<path>@<mtime>`` of the nimcache manifest ``<member>.json`` under
  ## ``scratch``. Nim rewrites the manifest whenever Phase 1 runs, so an
  ## unchanged list means the emit cache was reused.
  for f in nimcacheFiles(scratch, member & ".json"):
    result.add(f & "@" & $getLastModificationTime(f))

proc emitStored(conv: LanguageConvention; scratch: string;
                request: ProviderGraphRequest): GraphFragment =
  ## Emit until the result is stored for reuse, and require that it was: a
  ## test of what makes a stored manifest stale must start from one, or the
  ## next emit re-runs Phase 1 for want of a sidecar whatever the change.
  primeEmitCache(conv, scratch, request)
  result = conv.emitFragment(scratch, request)
  require nimcacheFiles(scratch,
    "nim-c-compileonly.repro-emit-fingerprint").len == 1

suite "nim convention emit cache: inputs Nim reports reading":

  test "editing a file that config.nims includes re-runs Phase 1":
    let scratch = getTempDir() / "test_nim_convention_nims_include"
    writeDepProbeProject(scratch, "nimsInclude", "nims_include")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "src" / "nims_include.nim", "echo \"nims include\"\n")
    writeFile(scratch / "src" / "config.nims", "include \"flags.nims\"\n")
    writeFile(scratch / "src" / "flags.nims",
      "switch(\"passC\", \"-DREPRO_DEP_SENTINEL_ONE=1\")\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      let fragment1 = emitStored(conv, scratch, request)
      check anyArgvCarries(phase2Argvs(fragment1), "REPRO_DEP_SENTINEL_ONE")
      # The included file is a declared input of the recorded Phase 1
      # action: Nim lists it in ``depfiles``.
      let phase1 = actionByPrefix(fragment1, "nim-c-compileonly-")
      require phase1.len == 1
      check declaresInput(phase1[0], scratch / "src" / "flags.nims")

      writeFile(scratch / "src" / "flags.nims",
        "switch(\"passC\", \"-DREPRO_DEP_SENTINEL_TWO=1\")\n")
      let second = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after editing src/flags.nims: " & $second
      check anyArgvCarries(second, "REPRO_DEP_SENTINEL_TWO")
      check not anyArgvCarries(second, "REPRO_DEP_SENTINEL_ONE")

  test "editing a module in a member's own src/ re-runs Phase 1":
    # Layout B: the entry is ``<root>/<member>/src/<member>.nim``, so its
    # modules are not under ``<root>/src/``.
    let scratch = getTempDir() / "test_nim_convention_layout_b_dep"
    writeDepProbeProject(scratch, "layoutB", "layout_b")
    defer:
      removeDir(scratch)
    let memberSrc = scratch / "layout_b" / "src"
    createDir(memberSrc)
    writeFile(memberSrc / "layout_b.nim",
      "import helper\necho helperValue()\n")
    writeFile(memberSrc / "helper.nim",
      "{.passC: \"-DREPRO_LAYOUTB_SENTINEL_ONE=1\".}\n" &
      "proc helperValue*(): int = 1\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      let fragment1 = emitStored(conv, scratch, request)
      check anyArgvCarries(phase2Argvs(fragment1),
        "REPRO_LAYOUTB_SENTINEL_ONE")
      let phase1 = actionByPrefix(fragment1, "nim-c-compileonly-")
      require phase1.len == 1
      check declaresInput(phase1[0], memberSrc / "helper.nim")

      writeFile(memberSrc / "helper.nim",
        "{.passC: \"-DREPRO_LAYOUTB_SENTINEL_TWO=1\".}\n" &
        "proc helperValue*(): int = 2\n")
      let second = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after editing layout_b/src/helper.nim: " &
        $second
      check anyArgvCarries(second, "REPRO_LAYOUTB_SENTINEL_TWO")
      check not anyArgvCarries(second, "REPRO_LAYOUTB_SENTINEL_ONE")

  test "editing a module reached through --path re-runs Phase 1":
    # The stand-in for a ``requires:`` package: a module outside the
    # project's ``src/`` that Nim finds through a search path.
    let scratch = getTempDir() / "test_nim_convention_path_dep"
    writeDepProbeProject(scratch, "pathDep", "path_dep")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    createDir(scratch / "vendor" / "pkg")
    writeFile(scratch / "src" / "path_dep.nim",
      "import vendored\necho vendoredValue()\n")
    writeFile(scratch / "src" / "config.nims",
      "switch(\"path\", thisDir() & \"/../vendor/pkg\")\n")
    writeFile(scratch / "vendor" / "pkg" / "vendored.nim",
      "{.passC: \"-DREPRO_PATHDEP_SENTINEL_ONE=1\".}\n" &
      "proc vendoredValue*(): int = 1\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      let fragment1 = emitStored(conv, scratch, request)
      check anyArgvCarries(phase2Argvs(fragment1),
        "REPRO_PATHDEP_SENTINEL_ONE")
      let phase1 = actionByPrefix(fragment1, "nim-c-compileonly-")
      require phase1.len == 1
      check declaresInput(phase1[0],
        scratch / "vendor" / "pkg" / "vendored.nim")

      writeFile(scratch / "vendor" / "pkg" / "vendored.nim",
        "{.passC: \"-DREPRO_PATHDEP_SENTINEL_TWO=1\".}\n" &
        "proc vendoredValue*(): int = 2\n")
      let second = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after editing vendor/pkg/vendored.nim: " &
        $second
      check anyArgvCarries(second, "REPRO_PATHDEP_SENTINEL_TWO")
      check not anyArgvCarries(second, "REPRO_PATHDEP_SENTINEL_ONE")

  test "an unchanged project still reuses the cached manifest":
    # The other direction: checking ``depfiles`` must not turn every emit
    # into a miss.
    let scratch = getTempDir() / "test_nim_convention_dep_reuse"
    writeDepProbeProject(scratch, "depReuse", "dep_reuse")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "src" / "dep_reuse.nim", "echo \"dep reuse\"\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      primeEmitCache(conv, scratch, request)
      discard conv.emitFragment(scratch, request)
      let before = manifestWriteTimes(scratch, "dep_reuse")
      require before.len == 1
      sleep(1100)
      discard conv.emitFragment(scratch, request)
      check manifestWriteTimes(scratch, "dep_reuse") == before

  test "a manifest without depfiles is not reused":
    # A manifest written before Phase 1 passed ``nimBetterRun`` has an
    # empty ``depfiles`` array, so no recorded hash supports reusing it.
    let scratch = getTempDir() / "test_nim_convention_dep_empty"
    writeDepProbeProject(scratch, "depEmpty", "dep_empty")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "src" / "dep_empty.nim", "echo \"dep empty\"\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      # The result must be stored, or the next emit re-runs Phase 1 for want
      # of a sidecar and the empty ``depfiles`` decides nothing.
      primeEmitCache(conv, scratch, request)
      discard conv.emitFragment(scratch, request)
      require nimcacheFiles(scratch,
        "nim-c-compileonly.repro-emit-fingerprint").len == 1
      let manifests = nimcacheFiles(scratch, "dep_empty.json")
      require manifests.len == 1
      let manifestPath = manifests[0]
      let node = parseJson(readFile(manifestPath))
      require node["depfiles"].len > 0
      node["depfiles"] = newJArray()
      writeFile(manifestPath, $node)
      discard conv.emitFragment(scratch, request)
      check parseJson(readFile(manifestPath))["depfiles"].len > 0

  test "a binary next to the entry source does not make Nim skip Phase 1":
    # With ``nimBetterRun`` defined, Nim exits 0 without writing anything
    # when its manifest looks current and its own output file (here
    # ``src/<entry>``, as a manual ``nim c`` writes it) has the recorded
    # modification time. The emit-time run removes the manifest first, and
    # the recorded action asks the engine to remove it, so neither is
    # skipped.
    let scratch = getTempDir() / "test_nim_convention_stray_binary"
    writeDepProbeProject(scratch, "strayBinary", "stray_binary")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "src" / "stray_binary.nim", "echo \"stray\"\n")
    writeFile(scratch / "src" / "stray_binary", "not really a binary\n")
    when defined(windows):
      writeFile(scratch / "src" / "stray_binary.exe", "not a binary\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      let fragment1 = conv.emitFragment(scratch, request)
      let phase1 = actionByPrefix(fragment1, "nim-c-compileonly-")
      require phase1.len == 1
      let manifests = nimcacheFiles(scratch, "stray_binary.json")
      require manifests.len == 1
      check manifests[0] in phase1[0].removeBeforeRun

      # Lose one generated C file, then change the emit-cache key with a
      # module nothing imports. Nim's own test sees no change, so only a
      # full run brings the C file back.
      let cFiles = nimcacheFiles(scratch, "@mstray_binary.nim.c")
      require cFiles.len == 1
      removeFile(cFiles[0])
      writeFile(scratch / "src" / "unused.nim", "discard\n")
      discard conv.emitFragment(scratch, request)
      check fileExists(cFiles[0])

  when not defined(windows):
    test "a project reached through a symlink declares each input once":
      let real = getTempDir() / "test_nim_convention_symlink_real"
      let link = getTempDir() / "test_nim_convention_symlink_link"
      writeDepProbeProject(real, "viaSymlink", "via_symlink")
      removeFile(link)
      defer:
        removeFile(link)
        removeDir(real)
      createDir(real / "src")
      writeFile(real / "src" / "via_symlink.nim",
        "import other\necho otherValue()\n")
      writeFile(real / "src" / "other.nim",
        "proc otherValue*(): int = 1\n")
      createSymlink(real, link)
      let conv = nim_convention.nimConvention()
      let request = dummyRequest(link)
      if not conv.recognize(link, request):
        skip("nim is not on PATH; the convention cannot emit")
      else:
        let phase1 = actionByPrefix(conv.emitFragment(link, request),
          "nim-c-compileonly-")
        require phase1.len == 1
        var resolved: seq[string] = @[]
        for input in phase1[0].inputs:
          let spelling = expandFilename(input)
          check spelling notin resolved
          resolved.add(spelling)
        check declaresInput(phase1[0], real / "src" / "other.nim")

# ---------------------------------------------------------------------------
# Emit-cache reuse is checked against what the io monitor saw Phase 1 read.
#
# Nim's ``depfiles`` lists the modules, config files and ``staticRead``
# payloads it read. It does not list a compile-time read Nim does not
# register (an environment variable, a ``readFile``, the output of
# ``staticExec``), nor a file Nim looked for and did not find, which it would
# choose in a module lookup once it exists. And it hashes config files and
# ``staticRead`` payloads only after the compile, so an edit made while Phase
# 1 runs is recorded with the new hash against a manifest compiled from the
# old content. Each of these let a cached manifest be reused after a change,
# and Phase 2 then ran stale compile commands. The eager Phase 1 run is
# therefore monitored, and its manifest is reused only while every read it
# observed would read the same, and only if nothing it read changed while it
# ran (Nim.md §"Cross-module ordering").
#
# Adversarial origin: a review of the emit cache, which showed with Nim
# 2.2.12 that a ``getEnv``, ``readFile`` or ``staticExec`` result reaches the
# C flags while ``depfiles`` lists only the module that made the read.
# No mocks: each scratch project goes through the real convention, the real
# ``nim`` on PATH and the real io monitor.
# ---------------------------------------------------------------------------

suite "nim convention emit cache: reads Nim does not register":

  test "an environment variable config.nims reads re-runs Phase 1":
    let scratch = getTempDir() / "test_nim_convention_env_read"
    writeDepProbeProject(scratch, "envRead", "env_read")
    defer:
      removeDir(scratch)
      delEnv("REPRO_NIM_EMIT_PROBE")
    createDir(scratch / "src")
    writeFile(scratch / "src" / "env_read.nim", "echo \"env read\"\n")
    writeFile(scratch / "src" / "config.nims",
      "switch(\"passC\", \"-DREPRO_ENV_SENTINEL_\" & " &
      "getEnv(\"REPRO_NIM_EMIT_PROBE\") & \"=1\")\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      putEnv("REPRO_NIM_EMIT_PROBE", "ONE")
      let fragment1 = emitStored(conv, scratch, request)
      let first = phase2Argvs(fragment1)
      check anyArgvCarries(first, "REPRO_ENV_SENTINEL_ONE")
      # The read is an evaluation input too, so a change re-invokes the
      # convention rather than serving the stored graph.
      var sawEnvInput = false
      for input in fragment1.evaluationInputs:
        if input.kind == gevHostFact and
            input.identity == "env:REPRO_NIM_EMIT_PROBE":
          sawEnvInput = true
          check input.digest == hostFactDigest(input.identity)
      check sawEnvInput
      # The sidecar holds the key as text; a variable may hold a secret, so
      # the key carries a digest of its value, never the value itself.
      let sidecars = nimcacheFiles(scratch,
        "nim-c-compileonly.repro-emit-fingerprint")
      require sidecars.len == 1
      let sidecarText = readFile(sidecars[0])
      check "env:REPRO_NIM_EMIT_PROBE=" in sidecarText
      check "REPRO_NIM_EMIT_PROBE=set:ONE" notin sidecarText
      check "=ONE" notin sidecarText
      putEnv("REPRO_NIM_EMIT_PROBE", "TWO")
      let second = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after changing REPRO_NIM_EMIT_PROBE: " &
        $second
      check anyArgvCarries(second, "REPRO_ENV_SENTINEL_TWO")
      check not anyArgvCarries(second, "REPRO_ENV_SENTINEL_ONE")

  test "a module created earlier on the search path re-runs Phase 1":
    # Nim searches a ``path`` added later before one added earlier, so a
    # ``helper.nim`` created in ``late/`` shadows the one in ``early/``. Before
    # it exists, Nim only probed for it.
    let scratch = getTempDir() / "test_nim_convention_shadowing_module"
    writeDepProbeProject(scratch, "shadowing", "shadowing")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    createDir(scratch / "early")
    createDir(scratch / "late")
    writeFile(scratch / "src" / "shadowing.nim",
      "import helper\necho helperValue()\n")
    writeFile(scratch / "src" / "config.nims",
      "switch(\"path\", thisDir() & \"/../early\")\n" &
      "switch(\"path\", thisDir() & \"/../late\")\n")
    writeFile(scratch / "early" / "helper.nim",
      "{.passC: \"-DREPRO_SHADOW_SENTINEL_EARLY=1\".}\n" &
      "proc helperValue*(): int = 1\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      let first = phase2Argvs(emitStored(conv, scratch, request))
      check anyArgvCarries(first, "REPRO_SHADOW_SENTINEL_EARLY")
      let manifests = nimcacheFiles(scratch, "shadowing.json")
      require manifests.len == 1
      let before = readFile(manifests[0])
      writeFile(scratch / "late" / "helper.nim",
        "{.passC: \"-DREPRO_SHADOW_SENTINEL_LATE=1\".}\n" &
        "proc helperValue*(): int = 2\n")
      let second = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after creating late/helper.nim: " & $second
      check readFile(manifests[0]) != before
      check anyArgvCarries(second, "REPRO_SHADOW_SENTINEL_LATE")
      check not anyArgvCarries(second, "REPRO_SHADOW_SENTINEL_EARLY")

  test "a file read with readFile or staticExec re-runs Phase 1":
    let scratch = getTempDir() / "test_nim_convention_unregistered_file"
    writeDepProbeProject(scratch, "unregisteredFile", "unregistered_file")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "src" / "unregistered_file.nim",
      "import std/os\n" &
      "{.passC: \"-DREPRO_RF_SENTINEL_\" & " &
      "static(readFile(currentSourcePath().parentDir / \"rf.txt\")) & " &
      "\"=1\".}\n" &
      "{.passC: \"-DREPRO_SE_SENTINEL_\" & " &
      "staticExec(\"cat se.txt\") & \"=1\".}\n" &
      "echo \"unregistered\"\n")
    writeFile(scratch / "src" / "rf.txt", "ONE")
    writeFile(scratch / "src" / "se.txt", "ONE")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      let first = phase2Argvs(emitStored(conv, scratch, request))
      check anyArgvCarries(first, "REPRO_RF_SENTINEL_ONE")
      check anyArgvCarries(first, "REPRO_SE_SENTINEL_ONE")
      writeFile(scratch / "src" / "rf.txt", "TWO")
      let second = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after editing src/rf.txt: " & $second
      check anyArgvCarries(second, "REPRO_RF_SENTINEL_TWO")
      # rf.txt was stamped before that run, so its result was stored, and
      # the edit below is tested against a stored manifest too.
      require nimcacheFiles(scratch,
        "nim-c-compileonly.repro-emit-fingerprint").len == 1
      writeFile(scratch / "src" / "se.txt", "TWO")
      let third = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after editing src/se.txt: " & $third
      check anyArgvCarries(third, "REPRO_SE_SENTINEL_TWO")
      check not anyArgvCarries(third, "REPRO_SE_SENTINEL_ONE")

  test "a file edited while Phase 1 runs does not make its manifest reusable":
    # The module reads ``flag.txt`` with ``staticRead``, which Nim records in
    # ``depfiles``, and then rewrites it during the same compile. Nim hashes
    # a ``staticRead`` payload only when it writes the manifest, so the
    # recorded hash is that of the new content while the C flags were taken
    # from the old. This is the edit an operator makes while Phase 1 runs,
    # made deterministic by letting the compile make it.
    let scratch = getTempDir() / "test_nim_convention_edit_during_run"
    writeDepProbeProject(scratch, "editDuringRun", "edit_during_run")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    let reader =
      "const flag = staticRead(\"flag.txt\")\n" &
      "{.passC: \"-DREPRO_RACE_SENTINEL_\" & flag & \"=1\".}\n" &
      "echo flag\n"
    writeFile(scratch / "src" / "edit_during_run.nim", reader)
    writeFile(scratch / "src" / "flag.txt", "ONE")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      # Start from a stored manifest, so that a manifest stored by the run
      # below is the only thing that could make the last emit reuse it.
      check anyArgvCarries(phase2Argvs(emitStored(conv, scratch, request)),
        "REPRO_RACE_SENTINEL_ONE")
      writeFile(scratch / "src" / "edit_during_run.nim", reader &
        "static:\n" &
        "  discard staticExec(\"printf TWO > flag.txt\")\n")
      let first = phase2Argvs(conv.emitFragment(scratch, request))
      check anyArgvCarries(first, "REPRO_RACE_SENTINEL_ONE")
      require readFile(scratch / "src" / "flag.txt") == "TWO"
      check nimcacheFiles(scratch,
        "nim-c-compileonly.repro-emit-fingerprint").len == 0
      let second = phase2Argvs(conv.emitFragment(scratch, request))
      checkpoint "phase-2 argv after the compile rewrote src/flag.txt: " &
        $second
      check anyArgvCarries(second, "REPRO_RACE_SENTINEL_TWO")
      check not anyArgvCarries(second, "REPRO_RACE_SENTINEL_ONE")

  test "what Phase 1 read becomes the fragment's evaluation inputs":
    # The engine re-invokes the convention only when an evaluation input of
    # its fragment changes (Project-Provider-Graph-Protocol.md §"Evaluation
    # Inputs"), so the reads that key the emit cache must be reported there
    # too: a module outside ``src/``, a lookup that found nothing, and
    # Nim's scan of a module's ancestors for ``*.nimble``, which is scoped
    # to the entries that match.
    let scratch = getTempDir() / "test_nim_convention_evaluation_inputs"
    writeDepProbeProject(scratch, "evalInputs", "eval_inputs")
    defer:
      removeDir(scratch)
    createDir(scratch / "src")
    createDir(scratch / "vendor")
    writeFile(scratch / "src" / "eval_inputs.nim",
      "import vendored\necho vendoredValue()\n")
    writeFile(scratch / "src" / "config.nims",
      "switch(\"path\", thisDir() & \"/../vendor\")\n")
    writeFile(scratch / "vendor" / "vendored.nim",
      "proc vendoredValue*(): int = 1\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      # The reads below are what the io monitor saw, so this case needs it
      # running from the first emit on.
      useGraphBuiltMonitorShim(ReprobuildRoot)
      proc checkInputs(fragment: GraphFragment; stored: bool) =
        var sawVendored = false
        var sawAbsentProbe = false
        var sawScopedScan = false
        var sawUnobserved = false
        for input in fragment.evaluationInputs:
          if input.kind == gevFileRead:
            if input.digest == UnobservedEvaluationDigest:
              sawUnobserved = true
            elif input.digest == "missing":
              if input.identity.endsWith(DirSep & "vendored.nim"):
                # Nim looked for the module beside the entry before it
                # searched ``vendor/``.
                sawAbsentProbe = true
            elif input.identity.endsWith("vendored.nim") and
                sameFile(input.identity, scratch / "vendor" / "vendored.nim"):
              sawVendored = true
          elif input.kind == gevDirectoryEnumeration and
              input.identity.endsWith("\0*.nimble"):
            sawScopedScan = true
        check sawVendored
        check sawAbsentProbe
        check sawScopedScan
        check sawUnobserved == not stored
      # The first emit cannot be stored: it reads paths no earlier run
      # stamped. Its fragment says so, and is produced again on every
      # refresh until an emit is stored.
      checkInputs(conv.emitFragment(scratch, request), stored = false)
      let stored = conv.emitFragment(scratch, request)
      require nimcacheFiles(scratch,
        "nim-c-compileonly.repro-emit-fingerprint").len == 1
      checkInputs(stored, stored = true)
      # A reused manifest reports the same reads.
      checkInputs(conv.emitFragment(scratch, request), stored = true)

  test "without a monitor Phase 1 runs on every emit and is never stored":
    # Nim.md §"Cross-module ordering": when the monitor cannot be started,
    # what Phase 1 read is unknown, so its manifest is used for this
    # evaluation only. ``REPRO_MONITOR_SHIM_LIB`` naming no file is a
    # monitor that cannot be started: io-mon refuses to fall back to
    # another shim.
    let scratch = getTempDir() / "test_nim_convention_no_monitor"
    writeDepProbeProject(scratch, "noMonitor", "no_monitor")
    let savedShim = getEnv("REPRO_MONITOR_SHIM_LIB")
    let hadShim = existsEnv("REPRO_MONITOR_SHIM_LIB")
    defer:
      removeDir(scratch)
      if hadShim: putEnv("REPRO_MONITOR_SHIM_LIB", savedShim)
      else: delEnv("REPRO_MONITOR_SHIM_LIB")
    createDir(scratch / "src")
    writeFile(scratch / "src" / "no_monitor.nim", "echo \"no monitor\"\n")
    let conv = nim_convention.nimConvention()
    let request = dummyRequest(scratch)
    if not conv.recognize(scratch, request):
      skip("nim is not on PATH; the convention cannot emit")
    else:
      putEnv("REPRO_MONITOR_SHIM_LIB", scratch / "no-such-shim.so")
      for round in 1 .. 3:
        let fragment = conv.emitFragment(scratch, request)
        checkpoint "round " & $round
        check phase2Argvs(fragment).len >= 1
        check nimcacheFiles(scratch,
          "nim-c-compileonly.repro-emit-fingerprint").len == 0
        var sawUnobserved = false
        for input in fragment.evaluationInputs:
          if input.kind == gevFileRead and
              input.digest == UnobservedEvaluationDigest:
            sawUnobserved = true
        check sawUnobserved
