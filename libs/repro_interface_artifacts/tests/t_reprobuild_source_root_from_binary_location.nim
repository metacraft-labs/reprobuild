# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts

import repro_dsl_stdlib/foreign_env/env_capture

# Real subprocess and bash boundaries; no mocked environment or capture.
if paramCount() == 2 and paramStr(1) == "--source-capture-child":
  let root = paramStr(2)
  let name = "REPROBUILD_TEST_CAPTURE_SRC"
  doAssert getEnv(name) == root
  clearSeededSourcePackageEnvironment()
  doAssert not existsEnv(name)
  doAssert not existsEnv(SeededSourceEnvironmentVar)
  let script = "export " & name & "=" & quoteShell(root)
  let ops = captureForeignEnvOps(
    [findExe("bash"), "-c", "printf '%s\\n' " & quoteShell(script)],
    root, root / "environment.bash")
  var matched = false
  for op in ops:
    if op.name == name:
      doAssert op.kind == feoSet and op.value == root
      matched = true
  doAssert matched
  echo root
  quit(0)

suite "reprobuild source root from binary location":

  test "local build binary resolves the checkout root":
    let root = createTempDir("reprobuild-source-root-", "")
    defer: removeDir(root)
    let marker = root / "libs" / "repro_project_dsl" / "src" /
      "repro_project_dsl.nim"
    createDir(marker.parentDir)
    writeFile(marker, "")

    let binary = root / "build" / "bin" / "repro"
    check reprobuildSourceRootFromBinaryLocation(binary) == root

  test "unrelated binary layout is not treated as a checkout":
    let root = createTempDir("reprobuild-not-source-root-", "")
    defer: removeDir(root)
    check reprobuildSourceRootFromBinaryLocation(
      root / "build" / "bin" / "repro") == ""

  test "build-time package root survives without an ambient override":
    let root = createTempDir("reprobuild-built-package-root-", "")
    defer: removeDir(root)
    let marker = root / "src" / "io_mon.nim"
    createDir(marker.parentDir)
    writeFile(marker, "")

    let envName = "REPROBUILD_TEST_SOURCE_ROOT"
    let hadEnv = existsEnv(envName)
    let oldEnv = getEnv(envName)
    delEnv(envName)
    defer:
      if hadEnv: putEnv(envName, oldEnv)
      else: delEnv(envName)

    check resolveBootstrapPackagePath(
      envName, newSeq[string](), "io_mon.nim", root) == root / "src"

  test "embedded roots are exported for nested compiler processes":
    let root = createTempDir("reprobuild-seeded-package-root-", "")
    defer: removeDir(root)
    let envName = "REPROBUILD_TEST_SEEDED_SOURCE_ROOT"
    let hadEnv = existsEnv(envName)
    let oldEnv = getEnv(envName)
    delEnv(envName)
    defer:
      if hadEnv: putEnv(envName, oldEnv)
      else: delEnv(envName)

    seedSourcePackageEnvironment([(envName, root)])
    check getEnv(envName) == root

    putEnv(envName, "explicit-override")
    seedSourcePackageEnvironment([(envName, root)])
    check getEnv(envName) == "explicit-override"

  test "relative embedded roots are not exported from a consumer cwd":
    let envName = "REPROBUILD_TEST_RELATIVE_SOURCE_ROOT"
    let hadEnv = existsEnv(envName)
    let oldEnv = getEnv(envName)
    delEnv(envName)
    defer:
      if hadEnv: putEnv(envName, oldEnv)
      else: delEnv(envName)

    # `.` exists but denotes a different tree after the CLI moves from its
    # build checkout into a consumer project or extraction scratch directory.
    seedSourcePackageEnvironment([(envName, ".")])
    check not existsEnv(envName)

  test "bootstrap flags mirror external adapter and runquota roots":
    let root = createTempDir("reprobuild-bootstrap-external-", "")
    defer: removeDir(root)
    let runnerRoot = root / "reprobuild-ct-test-runner"
    let adapterRoot = runnerRoot / "libs" / "ct_incremental_adapter" / "src"
    createDir(adapterRoot)
    writeFile(adapterRoot / "ct_incremental_adapter.nim", "")
    let runquotaRoot = root / "runquota"
    let runquotaCore = runquotaRoot / "libs" / "runquota_core" / "src"
    createDir(runquotaCore)
    writeFile(runquotaCore / "runquota_core.nim", "")

    let oldRunner = getEnv("REPRO_CT_TEST_RUNNER_SRC")
    let hadRunner = existsEnv("REPRO_CT_TEST_RUNNER_SRC")
    let oldRunquota = getEnv("RUNQUOTA_SRC")
    let hadRunquota = existsEnv("RUNQUOTA_SRC")
    # The incremental-test seam resolves the user override and then the flake
    # pin BEFORE this runner-hosted copy, and both are ordinarily set in the
    # environment this test runs in. Clear them, or the assertion below reads
    # a higher tier and says nothing about the arm it names.
    let oldCtSrc = getEnv("CODETRACER_SRC")
    let hadCtSrc = existsEnv("CODETRACER_SRC")
    let oldCtPinned = getEnv("CODETRACER_PINNED_SRC")
    let hadCtPinned = existsEnv("CODETRACER_PINNED_SRC")
    putEnv("REPRO_CT_TEST_RUNNER_SRC", runnerRoot)
    putEnv("RUNQUOTA_SRC", runquotaRoot)
    delEnv("CODETRACER_SRC")
    delEnv("CODETRACER_PINNED_SRC")
    defer:
      if hadRunner: putEnv("REPRO_CT_TEST_RUNNER_SRC", oldRunner)
      else: delEnv("REPRO_CT_TEST_RUNNER_SRC")
      if hadRunquota: putEnv("RUNQUOTA_SRC", oldRunquota)
      else: delEnv("RUNQUOTA_SRC")
      if hadCtSrc: putEnv("CODETRACER_SRC", oldCtSrc)
      else: delEnv("CODETRACER_SRC")
      if hadCtPinned: putEnv("CODETRACER_PINNED_SRC", oldCtPinned)
      else: delEnv("CODETRACER_PINNED_SRC")

    let flags = bootstrapSiblingPackagePathFlags(root / "reprobuild", root)
    check "--path:" & adapterRoot in flags
    check "--path:" & runquotaCore in flags

  test "compiler source provenance crosses a real child and is absent from capture":
    let root = createTempDir("repro-source-capture-", "")
    defer: removeDir(root)
    let name = "REPROBUILD_TEST_CAPTURE_SRC"
    let oldMarker = getEnv(SeededSourceEnvironmentVar)
    let hadMarker = existsEnv(SeededSourceEnvironmentVar)
    let oldValue = getEnv(name)
    let hadValue = existsEnv(name)
    delEnv(name)
    defer:
      if hadValue: putEnv(name, oldValue)
      else: delEnv(name)
      if hadMarker: putEnv(SeededSourceEnvironmentVar, oldMarker)
      else: delEnv(SeededSourceEnvironmentVar)

    seedSourcePackageEnvironment([(name, root)])
    check getEnv(name) == root
    let child = execCmdEx(quoteShell(getAppFilename()) &
      " --source-capture-child " & quoteShell(root))
    check child.exitCode == 0
    check child.output.strip() == root
    # The child's cleanup must not disturb the compiler parent's closure.
    check getEnv(name) == root

  test "capture cleanup preserves explicit caller values and later overrides":
    let root = createTempDir("repro-source-caller-", "")
    defer: removeDir(root)
    let name = "REPROBUILD_TEST_CAPTURE_SRC"
    let oldMarker = getEnv(SeededSourceEnvironmentVar)
    let hadMarker = existsEnv(SeededSourceEnvironmentVar)
    let oldValue = getEnv(name)
    let hadValue = existsEnv(name)
    defer:
      if hadValue: putEnv(name, oldValue)
      else: delEnv(name)
      if hadMarker: putEnv(SeededSourceEnvironmentVar, oldMarker)
      else: delEnv(SeededSourceEnvironmentVar)

    delEnv(SeededSourceEnvironmentVar)
    putEnv(name, root)
    seedSourcePackageEnvironment([(name, root)])
    clearSeededSourcePackageEnvironment()
    check getEnv(name) == root

    delEnv(name)
    seedSourcePackageEnvironment([(name, root)])
    putEnv(name, "later-explicit-override")
    clearSeededSourcePackageEnvironment()
    check getEnv(name) == "later-explicit-override"
    check not existsEnv(SeededSourceEnvironmentVar)
