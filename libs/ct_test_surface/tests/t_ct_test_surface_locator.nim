## t_ct_test_surface_locator — the canonical-surface lookup resolves in the
## documented order, and the identity mapping is exactly CodeTracer's.
##
## Why this exists
## ---------------
## Two separate things can silently make "Reprobuild consumes the canonical
## ``ct test`` surface" false while every test still passes.
##
## 1. *The lookup quietly falls back.* This repository already has a lookup
##    that ends at ``build/bin/repro_test_runner``, and the whole point of the
##    new one is that it has no such tail. A regression that added one would
##    make every downstream measurement pass while measuring the wrong
##    program. So the order is pinned here, including the fact that an
##    unresolvable surface yields ``none`` rather than something.
## 2. *The identity mapping drifts.* ``ctTestItemIdFor`` reconstructs
##    CodeTracer's ``TestItem.id`` from a case's ``suite``/``name``. If it
##    drifts, a consumer's set comparison silently degrades to "nothing
##    matches", which reads as "the surface found nothing" rather than as a
##    bug here. The values below are pinned against a real ``ct test``
##    document, quoted in the test body with the command that produced it.
##
## Mocking: the lookup tests use *real executables* — tiny shell scripts made
## executable in a temporary directory — rather than a stubbed ``findExe``.
## The proc under test is a ``PATH`` search, so replacing the filesystem would
## replace the thing being tested. No behaviour of the ``ct test`` surface is
## simulated anywhere in this file; the surface's own behaviour is asserted in
## ``tests/integration/t_ct_test_surface_case_addressability.nim`` against the
## real binary.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, strutils, tempfiles, unittest]

import ct_test_surface

proc writeExecutable(path: string) =
  writeFile(path, "#!/bin/sh\nexit 0\n")
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
                            fpGroupRead, fpGroupExec,
                            fpOthersRead, fpOthersExec})

template withEnvironment(pathValue, ctTestValue: string; body: untyped) =
  ## Run ``body`` with ``PATH`` and ``CT_TEST`` set exactly as given, and the
  ## previous values restored afterwards whatever happens.
  let
    savedPath = getEnv("PATH")
    savedCtTestExists = existsEnv(CtTestSurfaceEnvVar)
    savedCtTest = getEnv(CtTestSurfaceEnvVar)
  putEnv("PATH", pathValue)
  if ctTestValue.len > 0: putEnv(CtTestSurfaceEnvVar, ctTestValue)
  else: delEnv(CtTestSurfaceEnvVar)
  try:
    body
  finally:
    putEnv("PATH", savedPath)
    if savedCtTestExists: putEnv(CtTestSurfaceEnvVar, savedCtTest)
    else: delEnv(CtTestSurfaceEnvVar)

suite "ct_test_surface locator and identity mapping":

  test "an empty PATH with no CT_TEST resolves to nothing at all":
    # The negative case first, because it is the one a fallback would hide.
    # If this ever returns `some`, the lookup has grown a tail.
    let sandbox = createTempDir("ct-test-surface-empty-", "")
    defer: removeDir(sandbox)
    withEnvironment(sandbox, ""):
      let located = locateCtTestSurface()
      check located.isNone

  test "PATH resolution prefers ct-test over ct":
    let sandbox = createTempDir("ct-test-surface-path-", "")
    defer: removeDir(sandbox)
    writeExecutable(sandbox / "ct")
    writeExecutable(sandbox / "ct-test")
    withEnvironment(sandbox, ""):
      let located = locateCtTestSurface()
      require located.isSome
      check located.get.origin == ctsoPathCtTest
      check located.get.binary.endsWith("ct-test")

  test "ct is accepted when ct-test is absent":
    let sandbox = createTempDir("ct-test-surface-ct-", "")
    defer: removeDir(sandbox)
    writeExecutable(sandbox / "ct")
    withEnvironment(sandbox, ""):
      let located = locateCtTestSurface()
      require located.isSome
      check located.get.origin == ctsoPathCt
      check located.get.binary.endsWith("ct")

  test "CT_TEST outranks both PATH candidates":
    let sandbox = createTempDir("ct-test-surface-env-", "")
    defer: removeDir(sandbox)
    writeExecutable(sandbox / "ct")
    writeExecutable(sandbox / "ct-test")
    let explicit = sandbox / "explicit-ct-test"
    writeExecutable(explicit)
    withEnvironment(sandbox, explicit):
      let located = locateCtTestSurface()
      require located.isSome
      check located.get.origin == ctsoEnvironment
      check located.get.binary == absolutePath(explicit)

  test "a CT_TEST that names no file does not resolve to it":
    # An override that points at nothing must not silently become "use
    # whatever is on PATH under a lie about where it came from" — the origin
    # is part of the evidence, so a mis-set variable has to fall through
    # visibly to the PATH candidate and be labelled as one.
    let sandbox = createTempDir("ct-test-surface-badenv-", "")
    defer: removeDir(sandbox)
    writeExecutable(sandbox / "ct-test")
    withEnvironment(sandbox, sandbox / "does-not-exist"):
      let located = locateCtTestSurface()
      require located.isSome
      check located.get.origin == ctsoPathCtTest

  test "the lookup order description names every step in order":
    let described = lookupOrderDescription()
    check described.contains("$" & CtTestSurfaceEnvVar)
    check described.find("`ct-test` on PATH") < described.find("`ct` on PATH")
    check described.find("$" & CtTestSurfaceEnvVar) <
      described.find("`ct-test` on PATH")

  test "the identity mapping reproduces a real ct test item id":
    # Pinned against a document produced by the real surface:
    #
    #   ct-test test discover --workspace <repo> \
    #     --file libs/ct_test_interface/tests/t_smoke_ct_test_interface.nim \
    #     --json
    #
    # whose only `case` item carries exactly this `id`. Written as a literal
    # rather than recomputed, because a mapping asserted against itself
    # asserts nothing.
    check ctTestItemIdFor(
        "libs/ct_test_interface/tests/t_smoke_ct_test_interface.nim",
        "t_smoke_ct_test_interface", "t_smoke_ct_test_interface") ==
      "nim-unittest/nim/std/unittest/libs/ct_test_interface/tests/" &
      "t_smoke_ct_test_interface.nim::t_smoke_ct_test_interface::" &
      "t_smoke_ct_test_interface"

  test "a case declared outside any suite keeps the provider's empty head":
    # `::name`, not `name`. The leading empty component is how CodeTracer's
    # provider spells "no enclosing suite"; dropping it would make every
    # suiteless case in this repository unmatchable while every count still
    # agreed.
    check ctTestSelectorFor("", "solo") == "::solo"
    check ctTestItemIdFor("tests/unit/t_x.nim", "", "solo") ==
      "nim-unittest/nim/std/unittest/tests/unit/t_x.nim::::solo"

  test "backslash-separated paths normalise to the provider's spelling":
    check ctTestItemIdFor("tests\\unit\\t_x.nim", "S", "c") ==
      ctTestItemIdFor("tests/unit/t_x.nim", "S", "c")

  test "a relative CT_TEST is recorded as the absolute path it names":
    # `binary` is the resolved executable path, and the evidence artifact
    # hashes it; a relative spelling would name a different file the moment
    # the caller's working directory changed.
    let sandbox = createTempDir("ct-test-surface-relenv-", "")
    defer: removeDir(sandbox)
    writeExecutable(sandbox / "c")
    let savedDir = getCurrentDir()
    setCurrentDir(sandbox)
    try:
      withEnvironment(sandbox / "no-bin", "c"):
        let located = locateCtTestSurface()
        require located.isSome
        check located.get.origin == ctsoEnvironment
        check located.get.binary.isAbsolute
        check sameFile(located.get.binary, sandbox / "c")
    finally:
      setCurrentDir(savedDir)

  test "a CT_TEST that names a directory does not resolve to it":
    # `$CT_TEST` names a binary. A directory is not one, so the lookup goes on
    # to PATH and says that it did.
    let sandbox = createTempDir("ct-test-surface-direnv-", "")
    defer: removeDir(sandbox)
    writeExecutable(sandbox / "ct-test")
    createDir(sandbox / "a-directory")
    withEnvironment(sandbox, sandbox / "a-directory"):
      let located = locateCtTestSurface()
      require located.isSome
      check located.get.origin == ctsoPathCtTest
      check located.get.binary == sandbox / "ct-test"

  test "a PATH resolution records the PATH it searched":
    # The class-2 record: "`ct-test` was found" cannot be re-checked without
    # knowing where it was looked for.
    let sandbox = createTempDir("ct-test-surface-searchpath-", "")
    defer: removeDir(sandbox)
    let empty = sandbox / "empty"
    let tools = sandbox / "tools"
    createDir(empty)
    createDir(tools)
    writeExecutable(tools / "ct")
    let searched = empty & $PathSep & tools
    withEnvironment(searched, ""):
      let located = locateCtTestSurface()
      require located.isSome
      check located.get.origin == ctsoPathCt
      check located.get.searchPath == searched

  test "a CT_TEST resolution records no search path, because none ran":
    let sandbox = createTempDir("ct-test-surface-envpath-", "")
    defer: removeDir(sandbox)
    writeExecutable(sandbox / "ct-test")
    let explicit = sandbox / "explicit-ct-test"
    writeExecutable(explicit)
    withEnvironment(sandbox, explicit):
      let located = locateCtTestSurface()
      require located.isSome
      check located.get.origin == ctsoEnvironment
      check located.get.searchPath == ""

  test "the lookup order description is the sentence an operator reads":
    # The README's "Lookup order" section, as the diagnostic prints it.
    check lookupOrderDescription() ==
      "$CT_TEST, then `ct-test` on PATH, then `ct` on PATH"

  test "the identity mapping folds case and blanks the way the surface does":
    # Pinned against the real surface: this file's own first case, as
    #
    #   ct-test test discover --workspace <repo> \
    #     --file libs/ct_test_surface/tests/t_ct_test_surface_locator.nim \
    #     --json
    #
    # lists it. The case name carries capitals, and both names carry blanks.
    check ctTestItemIdFor(
        "libs/ct_test_surface/tests/t_ct_test_surface_locator.nim",
        "ct_test_surface locator and identity mapping",
        "an empty PATH with no CT_TEST resolves to nothing at all") ==
      "nim-unittest/nim/std/unittest/libs/ct_test_surface/tests/" &
      "t_ct_test_surface_locator.nim::" &
      "ct_test_surface-locator-and-identity-mapping::" &
      "an-empty-path-with-no-ct_test-resolves-to-nothing-at-all"

  test "the identity mapping strips the selector's ends and collapses runs":
    # Pinned against the real surface over a file declaring
    #
    #   suite "Mixed  CaseSuite":
    #     test "  Lead and trail  ": ...
    #     test "Runs    of blanks": ...
    #
    # (`ct-test test discover --workspace <dir> --file <that file> --json`).
    # The selector is stripped as a whole, so the case's leading blanks
    # survive as one hyphen after `::` and its trailing blanks vanish; a run
    # of four blanks is one hyphen.
    check ctTestItemIdFor("tests/t_fx.nim", "Mixed  CaseSuite",
                          "  Lead and trail  ") ==
      "nim-unittest/nim/std/unittest/tests/t_fx.nim::" &
      "mixed-casesuite::-lead-and-trail"
    check ctTestItemIdFor("tests/t_fx.nim", "Mixed  CaseSuite",
                          "Runs    of blanks") ==
      "nim-unittest/nim/std/unittest/tests/t_fx.nim::" &
      "mixed-casesuite::runs-of-blanks"

  test "a tab in a case name is a blank like any other":
    # CodeTracer's `contracts.normalizeIdComponent` maps a tab to `-` before
    # collapsing, so a tab-separated name and a space-separated one share an
    # identity.
    check normalizeIdComponent("Tab\tSeparated\t\tName") ==
      "tab-separated-name"
    check ctTestItemIdFor("t.nim", "S", "a\tb") ==
      ctTestItemIdFor("t.nim", "S", "a b")
