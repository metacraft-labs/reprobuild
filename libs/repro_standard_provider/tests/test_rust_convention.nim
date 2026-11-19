## M4 + M13 + M22 verification: Rust language convention.
##
## Tests against the in-tree fixture at
## ``reprobuild-examples/rust/binary/`` for the positive recognise path
## and the two-action emit-fragment path. Library-only / workspace /
## multi-bin recognise are exercised against scratch fixtures under the
## test's temp dir (no need for the real ``rust/library`` / ``rust/workspace``
## fixtures here — the E2E validators cover those end-to-end).
##
## Coverage:
##   * ``recognize`` returns true for the canonical binary fixture
##   * ``recognize`` returns true when ``build.rs`` is present (M6 — the
##     convention now claims the project and ``emitFragment`` routes to
##     the Mode B crude fallback internally). Runs only when rustc/cargo
##     are on PATH; without them the toolchain probe returns false for
##     unrelated reasons and the positive-recognise assertion degrades to
##     a checkpoint.
##   * ``recognize`` returns true for library-only crates (``src/lib.rs``
##     present, no ``src/main.rs``) — M13 graduation.
##   * ``recognize`` returns true for workspace manifests (``[workspace]``
##     declared at root) — M13 graduation.
##   * ``recognize`` returns true for ``[[bin]]`` array entries (multi-bin
##     crates with no conventional ``src/main.rs``) — M13 graduation.
##   * ``recognize`` returns false when:
##       - ``Cargo.toml`` is absent (not a Cargo project)
##       - ``uses:`` lists ``python`` instead of ``rust`` / ``cargo``
##   * ``emitFragment`` against the canonical (binary-only) fixture produces:
##       - no ``rustc-metadata-*`` action: a binary has no metadata pass
##       - exactly one ``rustc-link-*`` action with ``--emit=link,dep-info``
##         and no deps
##       - it carries a ``depfile`` and ``dependencyPolicy ==
##         bdpMakeDepfile``
##       - it is in the ``compile`` pool
##
## The fragment test depends on ``rustc`` AND ``cargo`` being on PATH
## because the convention invokes ``cargo metadata`` eagerly at emit time
## (``Standard-Provider-Implementation.milestones.org §M4, Option 1``).
## When either is missing we skip the emit assertions — the recognise
## assertions still run because they short-circuit to ``false`` on a
## missing toolchain.
##
## The negative-recognise cases are hermetic *except* that they also
## need ``rustc`` and ``cargo`` on PATH to assert the deeper rejection
## paths (workspace/build.rs/missing-source). When the toolchain is
## absent the recognise check exits ``false`` for unrelated reasons (no
## rustc on PATH) — that's still a valid ``false`` so the test passes,
## but the rejection-reason coverage degrades; the e2e validator picks up
## that gap by exercising the full path against a real toolchain.

import std/[os, osproc, streams, strtabs, strutils, tables, unittest]
import repro_test_support/reasoned_skip
import repro_test_support

import repro_core
import repro_provider_runtime
import repro_project_dsl
import repro_standard_provider/convention
import repro_standard_provider/conventions/rust as rust_convention

let
  ## ``parentDir`` four times from
  ## ``libs/repro_standard_provider/tests/test_rust_convention.nim``
  ## lands at the ``reprobuild/`` repo root. The fixture lives in the
  ## sibling ``reprobuild-examples`` checkout under ``D:/metacraft/``,
  ## so we take one more parent.
  ReprobuildRoot = currentSourcePath.parentDir.parentDir.parentDir.parentDir
  MetacraftRoot = workspaceRootForRepo(ReprobuildRoot)
  FixtureRoot = MetacraftRoot / "reprobuild-examples" / "rust" / "binary"
  FixtureCrateName = "rust_binary_example"
  TestFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "rust" / "library-with-tests"
  WorkspaceChainFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "rust" / "workspace-lib-chain"
  CdylibFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "rust" / "cdylib"
  CratesIoFixtureRoot =
    MetacraftRoot / "reprobuild-examples" / "rust" / "binary-with-crates-io"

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

proc rustToolchainAvailable(): bool =
  findExe("rustc").len > 0 and findExe("cargo").len > 0

suite "rust convention M4":

  test "recognize: positive — canonical fixture":
    let conv = rust_convention.rustConvention()
    check conv.name == "rust"
    if not fileExists(FixtureRoot / "reprobuild.nim"):
      checkpoint "fixture missing — looked at " & FixtureRoot
      fail()
    let request = dummyRequest(FixtureRoot)
    if not rustToolchainAvailable():
      checkpoint "rustc/cargo not on PATH — positive recognize will return false"
      check not conv.recognize(FixtureRoot, request)
    else:
      check conv.recognize(FixtureRoot, request)

  test "recognize: positive — build.rs is present (M6 relaxation)":
    # Prior to M6 the convention rejected build.rs projects so the
    # dispatch loop fell through to "no convention matched". M6 routes
    # build.rs through the Mode B crude fallback inside emitFragment, so
    # recognize now claims the project (provided rustc/cargo are on
    # PATH — same toolchain-probe gate as the positive M4 test).
    let scratch = getTempDir() / "test_rust_convention_build_rs"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package fakeBuildRsExample:\n" &
      "  uses:\n" &
      "    \"rust >=1.80\"\n" &
      "\n" &
      "  executable fake_build_rs:\n" &
      "    discard\n")
    writeFile(scratch / "Cargo.toml",
      "[package]\n" &
      "name = \"fake-build-rs\"\n" &
      "version = \"0.1.0\"\n" &
      "edition = \"2024\"\n" &
      "publish = false\n")
    writeFile(scratch / "src" / "main.rs",
      "fn main() { println!(\"unused\"); }\n")
    writeFile(scratch / "build.rs",
      "fn main() { println!(\"cargo:rerun-if-changed=build.rs\"); }\n")
    defer:
      removeDir(scratch)
    let conv = rust_convention.rustConvention()
    let request = dummyRequest(scratch)
    if not rustToolchainAvailable():
      checkpoint "rustc/cargo not on PATH — recognise will short-circuit to false"
      check not conv.recognize(scratch, request)
    else:
      check conv.recognize(scratch, request)

  test "recognize: positive — library-only crate (M13)":
    # M13: a crate with only ``src/lib.rs`` (no ``src/main.rs``) is now
    # recognised. The convention spec (Rust.md §"Mode A — Fine-grained
    # build graph") explicitly supports library targets via
    # ``--crate-type lib --emit=link,dep-info`` producing ``lib<n>.rlib``.
    let scratch = getTempDir() / "test_rust_convention_library_only"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package fakeLibExample:\n" &
      "  uses:\n" &
      "    \"rust >=1.80\"\n" &
      "\n" &
      "  library fake_lib\n")
    writeFile(scratch / "Cargo.toml",
      "[package]\n" &
      "name = \"fake-lib\"\n" &
      "version = \"0.1.0\"\n" &
      "edition = \"2024\"\n" &
      "publish = false\n")
    writeFile(scratch / "src" / "lib.rs",
      "pub fn unused() -> i32 { 42 }\n")
    defer:
      removeDir(scratch)
    let conv = rust_convention.rustConvention()
    let request = dummyRequest(scratch)
    if not rustToolchainAvailable():
      checkpoint "rustc/cargo not on PATH — library-only recognise will short-circuit to false"
      check not conv.recognize(scratch, request)
    else:
      check conv.recognize(scratch, request)

  test "recognize: positive — [workspace] in Cargo.toml (M13)":
    # M13: previously rejected ([workspace] was a hard-fail in recognize).
    # The convention now claims the project and ``cargo metadata``
    # enumerates workspace members at emit time. The scratch fixture
    # carries a single member to keep the test hermetic — the real
    # ``rust/workspace`` example covers the multi-member path end-to-end
    # via the E2E validator.
    let scratch = getTempDir() / "test_rust_convention_workspace"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "member-a" / "src")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package fakeWorkspaceExample:\n" &
      "  uses:\n" &
      "    \"rust >=1.80\"\n" &
      "\n" &
      "  executable member_a:\n" &
      "    discard\n")
    writeFile(scratch / "Cargo.toml",
      "[workspace]\n" &
      "resolver = \"2\"\n" &
      "members = [\"member-a\"]\n")
    writeFile(scratch / "member-a" / "Cargo.toml",
      "[package]\n" &
      "name = \"member-a\"\n" &
      "version = \"0.1.0\"\n" &
      "edition = \"2024\"\n" &
      "publish = false\n" &
      "\n" &
      "[[bin]]\n" &
      "name = \"member_a\"\n" &
      "path = \"src/main.rs\"\n")
    writeFile(scratch / "member-a" / "src" / "main.rs",
      "fn main() { println!(\"unused\"); }\n")
    defer:
      removeDir(scratch)
    let conv = rust_convention.rustConvention()
    let request = dummyRequest(scratch)
    if not rustToolchainAvailable():
      checkpoint "rustc/cargo not on PATH — workspace recognise will short-circuit to false"
      check not conv.recognize(scratch, request)
    else:
      check conv.recognize(scratch, request)

  test "recognize: positive — [[bin]] array in Cargo.toml (M13)":
    # M13: explicit ``[[bin]]`` table entries (with non-default ``path =``)
    # are recognised. No ``src/main.rs`` exists at the root — the bin
    # source lives under ``bin/alpha.rs`` per the manifest.
    let scratch = getTempDir() / "test_rust_convention_multi_bin"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src" / "bins")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package fakeMultiBinExample:\n" &
      "  uses:\n" &
      "    \"rust >=1.80\"\n" &
      "\n" &
      "  executable alpha:\n" &
      "    discard\n" &
      "  executable beta:\n" &
      "    discard\n")
    writeFile(scratch / "Cargo.toml",
      "[package]\n" &
      "name = \"fake-multi-bin\"\n" &
      "version = \"0.1.0\"\n" &
      "edition = \"2024\"\n" &
      "publish = false\n" &
      "\n" &
      "[[bin]]\n" &
      "name = \"alpha\"\n" &
      "path = \"src/bins/alpha.rs\"\n" &
      "\n" &
      "[[bin]]\n" &
      "name = \"beta\"\n" &
      "path = \"src/bins/beta.rs\"\n")
    writeFile(scratch / "src" / "bins" / "alpha.rs",
      "fn main() { println!(\"alpha\"); }\n")
    writeFile(scratch / "src" / "bins" / "beta.rs",
      "fn main() { println!(\"beta\"); }\n")
    defer:
      removeDir(scratch)
    let conv = rust_convention.rustConvention()
    let request = dummyRequest(scratch)
    if not rustToolchainAvailable():
      checkpoint "rustc/cargo not on PATH — multi-bin recognise will short-circuit to false"
      check not conv.recognize(scratch, request)
    else:
      check conv.recognize(scratch, request)

  test "recognize: negative — no Cargo.toml":
    let scratch = getTempDir() / "test_rust_convention_no_cargo"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package fakeNoCargoExample:\n" &
      "  uses:\n" &
      "    \"rust >=1.80\"\n" &
      "\n" &
      "  executable fake_no_cargo:\n" &
      "    discard\n")
    writeFile(scratch / "src" / "main.rs",
      "fn main() { println!(\"unused\"); }\n")
    defer:
      removeDir(scratch)
    let conv = rust_convention.rustConvention()
    let request = dummyRequest(scratch)
    check not conv.recognize(scratch, request)

  test "recognize: negative — uses lists python instead of rust/cargo":
    let scratch = getTempDir() / "test_rust_convention_python_uses"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package fakePythonExample:\n" &
      "  uses:\n" &
      "    \"python >=3.10\"\n" &
      "\n" &
      "  executable fake_python:\n" &
      "    discard\n")
    writeFile(scratch / "Cargo.toml",
      "[package]\n" &
      "name = \"fake-python\"\n" &
      "version = \"0.1.0\"\n" &
      "edition = \"2024\"\n")
    writeFile(scratch / "src" / "main.rs",
      "fn main() { println!(\"unused\"); }\n")
    defer:
      removeDir(scratch)
    let conv = rust_convention.rustConvention()
    let request = dummyRequest(scratch)
    check not conv.recognize(scratch, request)

  test "emitFragment: a binary gets one link action and no metadata pass":
    # A binary crate skips the metadata-only pass: pipelining exists so
    # that dependents can type-check against a library's metadata early,
    # and nothing depends on a binary. Cargo emits ``--emit=dep-info,link``
    # for a binary unit too.
    if not rustToolchainAvailable():
      skip("rustc or cargo not on PATH")
    else:
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(FixtureRoot)
      require conv.recognize(FixtureRoot, request)
      let fragment = conv.emitFragment(FixtureRoot, request)

      var metadataActions: seq[BuildActionDef] = @[]
      var linkActions: seq[BuildActionDef] = @[]
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        let argv = inlineArgvOf(action)
        if argv.len == 0:
          continue
        if action.id.startsWith("rustc-metadata-"):
          metadataActions.add(action)
        elif action.id.startsWith("rustc-link-"):
          linkActions.add(action)

      # No metadata pass, and nothing with ``--emit=metadata``.
      check metadataActions.len == 0
      for action in linkActions:
        check "--emit=metadata,dep-info" notin inlineArgvOf(action)

      # Exactly one rustc-link action; argv carries --emit=link,dep-info;
      # it depends on no metadata action; output ends with the binary path.
      check linkActions.len == 1
      let linkAction = linkActions[0]
      let linkArgv = inlineArgvOf(linkAction)
      check "--emit=link,dep-info" in linkArgv
      check "--crate-name" in linkArgv
      check FixtureCrateName in linkArgv
      check "--edition" in linkArgv
      check "--crate-type" in linkArgv
      check "bin" in linkArgv
      check linkArgv[^1].endsWith("main.rs")
      check linkAction.deps.len == 0
      check linkAction.depfile.len > 0
      check linkAction.dependencyPolicy.kind == bdpMakeDepfile
      check linkAction.pool == "compile"

      # Link output is the executable under <scratch>/<crate>/bin.
      let primaryOutput = linkAction.outputs[0]
      when defined(windows):
        check primaryOutput.endsWith(FixtureCrateName & ".exe")
      else:
        check primaryOutput.endsWith(FixtureCrateName)

      # With no metadata pass there is no rmeta of its own for the link
      # action to consume.
      for inp in linkAction.inputs:
        check not inp.endsWith(".rmeta")

  # --- M22: integration-test discovery -------------------------------------

  test "emitFragment M22: library-with-tests emits a non-default test target":
    # The library-with-tests fixture ships exactly one
    # ``tests/test_greet.rs`` integration test. The M22 surface asks
    # cargo metadata to surface the ``kind=["test"]`` target, then emits
    # a (compile, run, stamp) action triple per test under a
    # non-default ``test`` target. The default target stays bin/lib-only.
    if not rustToolchainAvailable():
      skip("rustc or cargo not on PATH")
    elif not fileExists(TestFixtureRoot / "reprobuild.nim"):
      checkpoint "fixture missing — looked at " & TestFixtureRoot
      fail()
    else:
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(TestFixtureRoot)
      require conv.recognize(TestFixtureRoot, request)
      let fragment = conv.emitFragment(TestFixtureRoot, request)

      var compileActions: seq[BuildActionDef] = @[]
      var runActions: seq[BuildActionDef] = @[]
      var stampActions: seq[BuildActionDef] = @[]
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        if action.id.startsWith("rustc-test-compile-"):
          compileActions.add(action)
        elif action.id.startsWith("rustc-test-run-"):
          runActions.add(action)
        elif action.id.startsWith("rustc-test-stamp-"):
          stampActions.add(action)

      check compileActions.len == 1
      check runActions.len == 1
      check stampActions.len == 1

      let compileAction = compileActions[0]
      let compileArgv = inlineArgvOf(compileAction)
      check "--test" in compileArgv
      check "--crate-name" in compileArgv
      check "--edition" in compileArgv
      check "--emit=link" in compileArgv
      # The lib's rlib must be threaded as ``--extern <name>=<path>`` so
      # the test can ``use rust_library_with_tests_example::greet``.
      var sawExtern = false
      for arg in compileArgv:
        if arg.startsWith("rust_library_with_tests_example=") and
            arg.endsWith(".rlib"):
          sawExtern = true
          break
      check sawExtern
      check compileArgv[^1].endsWith("test_greet.rs")
      # Output is the test harness binary under ``<scratch>/<crate>/tests/``.
      check compileAction.outputs.len == 1
      let binaryOut = compileAction.outputs[0].replace('\\', '/')
      check "/tests/test_greet" in binaryOut
      when defined(windows):
        check binaryOut.endsWith(".exe")

      # Run action: depends on the compile, argv is just the binary.
      let runAction = runActions[0]
      check compileAction.id in runAction.deps
      let runArgv = inlineArgvOf(runAction)
      check runArgv.len == 1
      check runArgv[0] == compileAction.outputs[0]

      # Stamp action: depends on the run; output ends in .stamp.
      let stampAction = stampActions[0]
      check runAction.id in stampAction.deps
      check stampAction.outputs.len == 1
      let stampOut = stampAction.outputs[0].replace('\\', '/')
      check stampOut.endsWith("test_greet.stamp")
      check "/tests/" in stampOut

  test "emitFragment M22: rust/binary has no test actions":
    # Inverse cohort: the rust/binary fixture has no ``tests/`` directory
    # so the convention must not emit any ``rustc-test-*`` actions.
    if not rustToolchainAvailable():
      skip("rustc or cargo not on PATH")
    else:
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(FixtureRoot)
      require conv.recognize(FixtureRoot, request)
      let fragment = conv.emitFragment(FixtureRoot, request)
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        check not action.id.startsWith("rustc-test-compile-")
        check not action.id.startsWith("rustc-test-run-")
        check not action.id.startsWith("rustc-test-stamp-")

  # --- M23: workspace lib→lib chain ---------------------------------------

  test "emitFragment M23: workspace-lib-chain topological order":
    # M23 Part A: a workspace ``crate_a (lib) → crate_b (lib) → crate_c
    # (bin)`` must emit Pass A in topological order so crate_b's
    # metadata + link passes carry ``--extern crate_a=...`` flags
    # pointing at crate_a's already-emitted rmeta + rlib. Pass B's
    # crate_c bin similarly carries the full direct + transitive
    # ``--extern`` set (plus the transitive ``-L dependency`` paths).
    if not rustToolchainAvailable():
      skip("rustc or cargo not on PATH")
    elif not fileExists(WorkspaceChainFixtureRoot / "reprobuild.nim"):
      checkpoint "fixture missing — looked at " & WorkspaceChainFixtureRoot
      fail()
    else:
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(WorkspaceChainFixtureRoot)
      require conv.recognize(WorkspaceChainFixtureRoot, request)
      let fragment = conv.emitFragment(WorkspaceChainFixtureRoot, request)

      # Collect actions keyed on target name: an id is
      # ``rustc-<phase>-<package>.<kind>.<target>``.
      var metadataByCrate = initTable[string, BuildActionDef]()
      var linkByCrate = initTable[string, BuildActionDef]()
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        let crate = action.id.rsplit('.', maxsplit = 1)[^1]
        if action.id.startsWith("rustc-metadata-"):
          metadataByCrate[crate] = action
        elif action.id.startsWith("rustc-link-"):
          linkByCrate[crate] = action

      # Both libraries get both passes; the binary crate_c a link pass
      # alone (a binary has no metadata pass).
      check "crate_a" in metadataByCrate
      check "crate_a" in linkByCrate
      check "crate_b" in metadataByCrate
      check "crate_b" in linkByCrate
      check "crate_c" notin metadataByCrate
      check "crate_c" in linkByCrate
      check linkByCrate["crate_a"].id == "rustc-link-crate-a.lib.crate_a"
      check linkByCrate["crate_c"].id == "rustc-link-crate-c.bin.crate_c"

      # M23 Part A: crate_b's metadata pass must reference crate_a's
      # rmeta via ``--extern crate_a=...`` AND declare crate_a's
      # metadata action id in its deps.
      let crateBMetaArgv = inlineArgvOf(metadataByCrate["crate_b"])
      var sawCrateAExternInB = false
      for arg in crateBMetaArgv:
        if arg.startsWith("crate_a=") and arg.endsWith(".rmeta"):
          sawCrateAExternInB = true
          break
      check sawCrateAExternInB
      check metadataByCrate["crate_a"].id in metadataByCrate["crate_b"].deps

      # M23 Part A: crate_b's link pass must reference crate_a's rlib
      # and depend on crate_a's link action.
      let crateBLinkArgv = inlineArgvOf(linkByCrate["crate_b"])
      var sawCrateAExternRlibInB = false
      for arg in crateBLinkArgv:
        if arg.startsWith("crate_a=") and arg.endsWith(".rlib"):
          sawCrateAExternRlibInB = true
          break
      check sawCrateAExternRlibInB
      check linkByCrate["crate_a"].id in linkByCrate["crate_b"].deps

      # M23 transitive deps: crate_c (bin) directly depends on crate_b
      # only; ``--extern crate_b=...`` must be present. The transitive
      # crate_a is reached via ``-L dependency=<crate_a bin/deps dir>``
      # so we check for a ``-L`` flag referencing crate_a's dirs.
      let crateCLinkArgv = inlineArgvOf(linkByCrate["crate_c"])
      var sawCrateBExternInC = false
      var sawCrateASearchPathInC = false
      for arg in crateCLinkArgv:
        if arg.startsWith("crate_b=") and arg.endsWith(".rlib"):
          sawCrateBExternInC = true
        if arg.startsWith("dependency=") and arg.contains("crate_a"):
          sawCrateASearchPathInC = true
      check sawCrateBExternInC
      check sawCrateASearchPathInC
      # crate_c's link pass must list crate_b's link action in deps so
      # the engine waits for crate_b's rlib before linking crate_c.
      check linkByCrate["crate_b"].id in linkByCrate["crate_c"].deps

  # --- M23: cdylib variant ------------------------------------------------

  test "emitFragment M23: cdylib emits --crate-type cdylib link argv":
    # M23 Part C: a crate with ``crate-type = ["cdylib"]`` in Cargo.toml
    # must emit a rustc-link action whose argv carries ``--crate-type
    # cdylib`` and whose primary output is the platform-named dynamic
    # library (``<n>.dll`` on Windows, ``lib<n>.so/.dylib`` on POSIX).
    if not rustToolchainAvailable():
      skip("rustc or cargo not on PATH")
    elif not fileExists(CdylibFixtureRoot / "reprobuild.nim"):
      checkpoint "fixture missing — looked at " & CdylibFixtureRoot
      fail()
    else:
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(CdylibFixtureRoot)
      require conv.recognize(CdylibFixtureRoot, request)
      let fragment = conv.emitFragment(CdylibFixtureRoot, request)

      var metadataAction: BuildActionDef
      var linkAction: BuildActionDef
      var sawMetadata = false
      var sawLink = false
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        if action.id == "rustc-metadata-rust-cdylib-example.cdylib.rust_cdylib_example":
          metadataAction = action
          sawMetadata = true
        elif action.id == "rustc-link-rust-cdylib-example.cdylib.rust_cdylib_example":
          linkAction = action
          sawLink = true

      check sawMetadata
      check sawLink

      # Both passes must carry ``--crate-type cdylib`` (M23: per-target
      # crate-type selection, not the M13-era ``lib`` lumping).
      let metaArgv = inlineArgvOf(metadataAction)
      let linkArgv = inlineArgvOf(linkAction)
      var sawCdylibMeta = false
      var sawCdylibLink = false
      for i in 0 ..< metaArgv.len:
        if metaArgv[i] == "--crate-type" and i + 1 < metaArgv.len and
            metaArgv[i + 1] == "cdylib":
          sawCdylibMeta = true
          break
      for i in 0 ..< linkArgv.len:
        if linkArgv[i] == "--crate-type" and i + 1 < linkArgv.len and
            linkArgv[i + 1] == "cdylib":
          sawCdylibLink = true
          break
      check sawCdylibMeta
      check sawCdylibLink

      # Link action's primary output must be the platform-named .dll /
      # .so / .dylib. We check basename rather than full path so the
      # test is host-agnostic.
      check linkAction.outputs.len >= 1
      let primaryOut = linkAction.outputs[0].extractFilename
      when defined(windows):
        check primaryOut == "rust_cdylib_example.dll"
      elif defined(macosx):
        check primaryOut == "librust_cdylib_example.dylib"
      else:
        check primaryOut == "librust_cdylib_example.so"

  # --- M23: external crates.io dep ----------------------------------------

  test "emitFragment M23: project with crates.io dep routes to Mode B":
    # M23 Part B (scoped-down): when a project pulls in a crates.io
    # registry dep, the convention currently routes the WHOLE project
    # through the Mode B crude fallback. The crude path emits exactly
    # one ``cargo build --release --locked --offline`` action under a
    # ``project:crude-rust_binary_with_crates_io`` (or similar) id. We
    # don't assert the exact id (crude action ids encode the package
    # name, which varies per fixture); we just check that NO
    # ``rustc-metadata-*`` / ``rustc-link-*`` actions are emitted
    # (those would mean the convention tried Mode A and would fail at
    # rustc-resolve time).
    if not rustToolchainAvailable():
      skip("rustc or cargo not on PATH")
    elif not fileExists(CratesIoFixtureRoot / "reprobuild.nim"):
      checkpoint "fixture missing — looked at " & CratesIoFixtureRoot
      fail()
    else:
      # ``cargo metadata --no-deps --offline`` needs the crates.io
      # registry index to resolve the version specifier. If the host's
      # CARGO_HOME is empty (cold dev box) the convention's metadata
      # call fails. Skip cleanly rather than fail loud so the test
      # remains hermetic.
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(CratesIoFixtureRoot)
      if not conv.recognize(CratesIoFixtureRoot, request):
        skip("crates.io fixture not recognized — cargo metadata --offline " &
          "cannot resolve the registry dep from this host's CARGO_HOME")
      else:
        var fragmentOk = true
        var fragment: GraphFragment
        try:
          fragment = conv.emitFragment(CratesIoFixtureRoot, request)
        except CatchableError:
          # ``cargo metadata`` may fail offline if the crate isn't in
          # the host's CARGO_HOME registry — that's a host-env gap, not
          # a convention bug. Mark skip rather than fail loud.
          fragmentOk = false
        if not fragmentOk:
          skip("cargo metadata failed offline — the crates.io dep is not in " &
            "this host's CARGO_HOME registry")
        else:
          var sawMode = false
          for node in fragment.nodes:
            if node.kind != gnkAction:
              continue
            let action = decodeBuildActionPayload(toBytes(node.payload))
            # No Mode A rustc actions should be emitted.
            check not action.id.startsWith("rustc-metadata-")
            check not action.id.startsWith("rustc-link-")
            # The crude fallback id is ``crude-build-<sanitized-name>``
            # (per ``crudeActionIdFor`` in crude.nim).
            if action.id.startsWith("crude-build-"):
              sawMode = true
          check sawMode

  # --- Features and the crate environment ----------------------------------
  #
  # Rust.md §"Recognition" item 6 and §"Features, lints and the crate
  # environment" (reprobuild-pm). Mode A does no feature resolution, so a
  # workspace in which any package declares a feature or an optional
  # dependency builds in Mode B as a whole; and every Mode A ``rustc``
  # action runs with the variables Cargo sets for that kind of crate.
  # Written as the adversarial confirmation of reprobuild-pm issue
  # ``issues/2026-11-16-rust-mode-a-may-compile-crates-with-features-or-without-cargos-crate-environment.md``:
  # both tests failed before the convention carried the feature trigger
  # and the crate environment. No mocks: the convention runs the real
  # ``cargo metadata``, and the env test runs the real ``rustc`` with the
  # emitted argv and environment.

  test "emitFragment: a path-only workspace with a feature or optional dependency builds in Mode B":
    # Two path-only workspaces of two members each, where only ONE member
    # carries the trigger; the other is plain. The trigger is
    # workspace-wide, so neither member may get a Mode A action.
    #   * ``default-features``: a library with ``default = ["x"]`` that
    #     refuses to compile with ``x`` off. Mode A would compile it with
    #     no ``--cfg feature``, i.e. with its default features off, and
    #     hit the ``compile_error!``.
    #   * ``optional-dependency``: a library with an optional path
    #     dependency on its sibling and no ``[features]`` table.
    let cases = @[
      ("default-features",
        "[features]\n" &
        "default = [\"x\"]\n" &
        "x = []\n",
        "#[cfg(not(feature = \"x\"))]\n" &
        "compile_error!(\"x off\");\n" &
        "pub fn answer() -> i32 { 42 }\n"),
      ("optional-dependency",
        "[dependencies]\n" &
        "plain = { path = \"../plain\", optional = true }\n",
        "pub fn answer() -> i32 { 42 }\n"),
    ]
    for (caseName, triggerToml, triggerLib) in cases:
      checkpoint "case " & caseName
      let scratch = getTempDir() / ("test_rust_convention_features_" & caseName)
      if dirExists(scratch):
        removeDir(scratch)
      createDir(scratch / "plain" / "src")
      createDir(scratch / "trigger" / "src")
      writeFile(scratch / "reprobuild.nim",
        "import repro_project_dsl\n" &
        "package featuredWorkspace:\n" &
        "  uses:\n" &
        "    \"rust >=1.80\"\n" &
        "\n" &
        "  library trigger\n")
      writeFile(scratch / "Cargo.toml",
        "[workspace]\n" &
        "resolver = \"2\"\n" &
        "members = [\"plain\", \"trigger\"]\n")
      writeFile(scratch / "plain" / "Cargo.toml",
        "[package]\n" &
        "name = \"plain\"\n" &
        "version = \"0.1.0\"\n" &
        "edition = \"2021\"\n" &
        "publish = false\n")
      writeFile(scratch / "plain" / "src" / "lib.rs",
        "pub fn plain() -> i32 { 1 }\n")
      writeFile(scratch / "trigger" / "Cargo.toml",
        "[package]\n" &
        "name = \"trigger\"\n" &
        "version = \"0.1.0\"\n" &
        "edition = \"2021\"\n" &
        "publish = false\n" &
        "\n" & triggerToml)
      writeFile(scratch / "trigger" / "src" / "lib.rs", triggerLib)
      defer:
        removeDir(scratch)
      if not rustToolchainAvailable():
        skip("rustc or cargo not on PATH")
        break
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(scratch)
      require conv.recognize(scratch, request)
      let fragment = conv.emitFragment(scratch, request)
      var sawCrude = false
      var modeAIds: seq[string] = @[]
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        if action.id.startsWith("rustc-"):
          modeAIds.add(action.id)
        if action.id.startsWith("crude-build-"):
          sawCrude = true
      checkpoint caseName & ": Mode A actions emitted: " & $modeAIds
      check modeAIds.len == 0
      check sawCrude

  # --- Build scripts ---------------------------------------------------------
  #
  # Rust.md §"Recognition" item 5 (reprobuild-pm): Mode A runs no build
  # script, so a build script in any package sends the whole workspace to
  # Mode B. Written as the adversarial confirmation of reprobuild-pm issue
  # ``issues/2026-11-18-rust-mode-a-ignores-a-workspace-members-build-script.md``:
  # the convention used to look for ``<projectRoot>/build.rs`` only, so a
  # member's ``build.rs`` and a ``[package] build = "<path>"`` key both
  # stayed in Mode A and their scripts never ran. No mocks: the convention
  # runs the real ``cargo metadata``, and a real ``cargo build`` shows each
  # fixture is valid Cargo.

  test "emitFragment: a build script in any package sends the workspace to Mode B":
    # Each case's script prints ``cargo:rustc-cfg=from_build``, and the
    # crate defines its only public function under ``#[cfg(from_build)]``:
    # compiled without the script's output, the crate's dependant (or the
    # crate's users) do not build.
    #   * ``member-build-rs``: a virtual workspace whose member ``b`` has
    #     ``b/build.rs``; ``a`` depends on ``b``. The project root has none.
    #   * ``build-key``: a root package whose script is named by
    #     ``[package] build = "tools/gen.rs"``; there is no ``build.rs``.
    const script =
      "fn main() {\n" &
      "    println!(\"cargo:rustc-check-cfg=cfg(from_build)\");\n" &
      "    println!(\"cargo:rustc-cfg=from_build\");\n" &
      "}\n"
    const gatedLib =
      "#[cfg(from_build)]\n" &
      "pub fn answer() -> i32 { 42 }\n"
    const pkgHead =
      "version = \"0.1.0\"\n" &
      "edition = \"2021\"\n" &
      "publish = false\n"
    for caseName in ["member-build-rs", "build-key"]:
      checkpoint "case " & caseName
      let scratch = getTempDir() / ("test_rust_convention_build_script_" & caseName)
      if dirExists(scratch):
        removeDir(scratch)
      createDir(scratch)
      let libName = if caseName == "member-build-rs": "a" else: "keyed"
      writeFile(scratch / "reprobuild.nim",
        "import repro_project_dsl\n" &
        "package buildScriptWorkspace:\n" &
        "  uses:\n" &
        "    \"rust >=1.80\"\n" &
        "\n" &
        "  library " & libName & "\n")
      if caseName == "member-build-rs":
        createDir(scratch / "a" / "src")
        createDir(scratch / "b" / "src")
        writeFile(scratch / "Cargo.toml",
          "[workspace]\n" &
          "resolver = \"2\"\n" &
          "members = [\"a\", \"b\"]\n")
        writeFile(scratch / "a" / "Cargo.toml",
          "[package]\nname = \"a\"\n" & pkgHead &
          "\n[dependencies]\nb = { path = \"../b\" }\n")
        writeFile(scratch / "a" / "src" / "lib.rs",
          "pub fn twice() -> i32 { b::answer() * 2 }\n")
        writeFile(scratch / "b" / "Cargo.toml",
          "[package]\nname = \"b\"\n" & pkgHead)
        writeFile(scratch / "b" / "build.rs", script)
        writeFile(scratch / "b" / "src" / "lib.rs", gatedLib)
      else:
        createDir(scratch / "src")
        createDir(scratch / "tools")
        writeFile(scratch / "Cargo.toml",
          "[package]\nname = \"keyed\"\n" & pkgHead &
          "build = \"tools/gen.rs\"\n")
        writeFile(scratch / "tools" / "gen.rs", script)
        writeFile(scratch / "src" / "lib.rs",
          gatedLib & "pub fn twice() -> i32 { answer() * 2 }\n")
      defer:
        removeDir(scratch)
      require not fileExists(scratch / "build.rs")
      if not rustToolchainAvailable():
        skip("rustc or cargo not on PATH")
        break
      # The fixture is valid Cargo: with its script run, it builds.
      let (cargoOut, cargoCode) = execCmdEx(
        "cargo build --offline --quiet", workingDir = scratch)
      checkpoint caseName & ": cargo build: " & cargoOut
      require cargoCode == 0
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(scratch)
      require conv.recognize(scratch, request)
      let fragment = conv.emitFragment(scratch, request)
      var sawCrude = false
      var modeAIds: seq[string] = @[]
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        if action.id.startsWith("rustc-"):
          modeAIds.add(action.id)
        if action.id.startsWith("crude-build-"):
          sawCrude = true
      checkpoint caseName & ": Mode A actions emitted: " & $modeAIds
      check modeAIds.len == 0
      check sawCrude

  test "emitFragment: Mode A rustc actions carry the crate environment":
    # A binary that embeds ``env!("CARGO_PKG_VERSION")`` and
    # ``env!("CARGO_BIN_NAME")``. The emitted metadata and link actions
    # are run with real rustc, with the environment the action declares;
    # without the crate environment rustc rejects ``env!``.
    let scratch = getTempDir() / "test_rust_convention_crate_env"
    if dirExists(scratch):
      removeDir(scratch)
    createDir(scratch / "src")
    createDir(scratch / "tests")
    writeFile(scratch / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package crateEnvExample:\n" &
      "  uses:\n" &
      "    \"rust >=1.80\"\n" &
      "\n" &
      "  executable crate-env-bin\n")
    writeFile(scratch / "Cargo.toml",
      "[package]\n" &
      "name = \"crate-env\"\n" &
      "version = \"3.4.5-rc.1+build.7\"\n" &
      "edition = \"2021\"\n" &
      "authors = [\"A <a@example.com>\", \"B\"]\n" &
      "description = \"crate env probe\"\n" &
      "homepage = \"https://example.com/home\"\n" &
      "repository = \"https://example.com/repo\"\n" &
      "license = \"MIT\"\n" &
      "license-file = \"LICENSE.txt\"\n" &
      "rust-version = \"1.70\"\n" &
      "publish = false\n" &
      "\n" &
      "[lib]\n" &
      "name = \"crate_env\"\n" &
      "path = \"src/lib.rs\"\n" &
      "\n" &
      "[[bin]]\n" &
      "name = \"crate-env-bin\"\n" &
      "path = \"src/main.rs\"\n")
    writeFile(scratch / "README.md", "probe\n")
    writeFile(scratch / "LICENSE.txt", "probe\n")
    writeFile(scratch / "src" / "lib.rs",
      "pub const NAME: &str = env!(\"CARGO_PKG_NAME\");\n")
    writeFile(scratch / "src" / "main.rs",
      "fn main() {\n" &
      "    println!(\"{} {} {}\", env!(\"CARGO_PKG_VERSION\"),\n" &
      "        env!(\"CARGO_BIN_NAME\"), env!(\"CARGO_CRATE_NAME\"));\n" &
      "}\n")
    writeFile(scratch / "tests" / "probe.rs",
      "#[test]\n" &
      "fn bin_exe() { assert!(!env!(\"CARGO_BIN_EXE_crate-env-bin\").is_empty()); }\n")
    defer:
      removeDir(scratch)
    if not rustToolchainAvailable():
      skip("rustc or cargo not on PATH")
    else:
      let conv = rust_convention.rustConvention()
      let request = dummyRequest(scratch)
      require conv.recognize(scratch, request)
      let fragment = conv.emitFragment(scratch, request)
      var byId = initTable[string, BuildActionDef]()
      var order: seq[string] = @[]
      for node in fragment.nodes:
        if node.kind != gnkAction:
          continue
        let action = decodeBuildActionPayload(toBytes(node.payload))
        byId[action.id] = action
        order.add(action.id)

      proc envOf(action: BuildActionDef): Table[string, string] =
        for (name, value) in action.env:
          result[name] = value

      # Every rustc action declares the package-level variables.
      var rustcCount = 0
      for id in order:
        if not id.startsWith("rustc-") or id.startsWith("rustc-test-run-") or
            id.startsWith("rustc-test-stamp-"):
          continue
        inc rustcCount
        let env = envOf(byId[id])
        checkpoint "action " & id & " env: " & $env
        check env.getOrDefault("CARGO_PKG_NAME") == "crate-env"
        check env.getOrDefault("CARGO_PKG_VERSION") == "3.4.5-rc.1+build.7"
        check env.getOrDefault("CARGO_PKG_VERSION_MAJOR") == "3"
        check env.getOrDefault("CARGO_PKG_VERSION_MINOR") == "4"
        check env.getOrDefault("CARGO_PKG_VERSION_PATCH") == "5"
        check env.getOrDefault("CARGO_PKG_VERSION_PRE") == "rc.1"
        check env.getOrDefault("CARGO_PKG_AUTHORS") == "A <a@example.com>:B"
        check env.getOrDefault("CARGO_PKG_DESCRIPTION") == "crate env probe"
        check env.getOrDefault("CARGO_PKG_HOMEPAGE") == "https://example.com/home"
        check env.getOrDefault("CARGO_PKG_REPOSITORY") == "https://example.com/repo"
        check env.getOrDefault("CARGO_PKG_LICENSE") == "MIT"
        check env.getOrDefault("CARGO_PKG_LICENSE_FILE") == "LICENSE.txt"
        check env.getOrDefault("CARGO_PKG_RUST_VERSION") == "1.70"
        check env.getOrDefault("CARGO_PKG_README") == "README.md"
        check env.getOrDefault("CARGO_MANIFEST_PATH").endsWith("Cargo.toml")
        check env.getOrDefault("CARGO_MANIFEST_DIR") ==
          env.getOrDefault("CARGO_MANIFEST_PATH").parentDir
        check env.getOrDefault("CARGO_PRIMARY_PACKAGE") == "1"
        check env.getOrDefault("CARGO").len > 0
        check "CARGO_CRATE_NAME" in env
      check rustcCount == 4   # lib x2, bin x1 (no metadata pass), test compile

      # The integration test's compile sees the package's binary and a
      # target tmpdir, and depends on the binary's link action.
      var testCompileId = ""
      var binLinkId = ""
      for id in order:
        if id.startsWith("rustc-test-compile-"):
          testCompileId = id
        elif id.startsWith("rustc-link-") and
            byId[id].outputs[0].extractFilename.startsWith("crate_env_bin"):
          binLinkId = id
      require testCompileId.len > 0
      require binLinkId.len > 0
      let testEnv = envOf(byId[testCompileId])
      check testEnv.getOrDefault("CARGO_BIN_EXE_crate-env-bin") ==
        byId[binLinkId].outputs[0]
      check testEnv.getOrDefault("CARGO_TARGET_TMPDIR").len > 0
      check dirExists(testEnv.getOrDefault("CARGO_TARGET_TMPDIR"))
      check binLinkId in byId[testCompileId].deps
      var testRunId = ""
      for id in order:
        if id.startsWith("rustc-test-run-"):
          testRunId = id
      require testRunId.len > 0
      check testEnv.getOrDefault("CARGO_TARGET_TMPDIR") in
        byId[testRunId].scratchDirs
      # The binary's bytes are an input of both the test compile and the
      # run, and the run sees the variables a test reads at run time.
      check byId[binLinkId].outputs[0] in byId[testCompileId].inputs
      check byId[binLinkId].outputs[0] in byId[testRunId].inputs
      check binLinkId in byId[testRunId].deps
      let runEnv = envOf(byId[testRunId])
      check runEnv.getOrDefault("CARGO_BIN_EXE_crate-env-bin") ==
        byId[binLinkId].outputs[0]
      check runEnv.getOrDefault("CARGO_TARGET_TMPDIR") ==
        testEnv.getOrDefault("CARGO_TARGET_TMPDIR")
      check runEnv.getOrDefault("CARGO_MANIFEST_DIR").len > 0
      check "CARGO_CRATE_NAME" notin runEnv

      # Run the lib and bin actions with real rustc and the declared
      # environment, then run the binary.
      proc runAction(action: BuildActionDef): (string, int) =
        let argv = inlineArgvOf(action)
        var envTab = newStringTable(modeCaseSensitive)
        for k, v in envPairs():
          envTab[k] = v
        for (name, value) in action.env:
          envTab[name] = value
        let p = startProcess(argv[0], workingDir = scratch,
          args = argv[1 .. ^1], env = envTab,
          options = {poStdErrToStdOut})
        let output = p.outputStream.readAll()
        let code = p.waitForExit()
        p.close()
        (output, code)
      for prefix in ["rustc-metadata-", "rustc-link-"]:
        for id in order:
          if id.startsWith(prefix) and
              byId[id].outputs[0].extractFilename.startsWith("libcrate_env-"):
            let (output, code) = runAction(byId[id])
            checkpoint id & ": " & output
            check code == 0
      for prefix in ["rustc-metadata-", "rustc-link-"]:
        for id in order:
          if id.startsWith(prefix) and not
              byId[id].outputs[0].extractFilename.startsWith("libcrate_env-"):
            let (output, code) = runAction(byId[id])
            checkpoint id & ": " & output
            check code == 0
      let binOut = byId[binLinkId].outputs[0]
      require fileExists(binOut)
      let (runOut, runCode) = execCmdEx(quoteShell(binOut))
      check runCode == 0
      check runOut.strip == "3.4.5-rc.1+build.7 crate-env-bin crate_env_bin"
