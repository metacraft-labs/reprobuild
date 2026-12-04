## A home-profile compile refuses a configuration file above or beside the
## profile that another account wrote or can replace -- the rule the recipe
## compiles apply (`requireTrustedRecipeConfiguration`, in
## `repro_core/nim_configuration_trust`).
##
## Three compiles have a profile as Nim's main module: the profile compile
## (`compileProfileExecutable`, the compile edge's body), the configuration
## dump (`resolveProfileNimConfig`) and the per-platform `nim check` probes
## (`runProfilePlatformProbes`). Each makes Nim read `nim.cfg` and evaluate
## `config.nims` in every ancestor of the profile's directory with this
## user's privileges. Each case plants a `config.nims` that writes a marker
## file when Nim evaluates it, so the test observes the evaluation itself
## rather than a proxy for it.
##
## An account other than this one cannot be created without privilege, so
## the directly observable cases are the ones this user can stage: a
## configuration file in a directory any account can write (and that is not
## sticky), and one any account can write itself. The other-account cases are
## covered against the shared pure decision (`recipeConfigEntryRefusal`) in
## `libs/repro_interface_artifacts/tests/t_recipe_configuration_trust_decision.nim`.
## This file uses only entry points that predate the fix, so it builds -- and
## fails -- against the unfixed code. The positive controls show that the
## same chain IS evaluated when it is trustworthy, including for a profile
## written straight into a sticky world-writable directory such as `/tmp`
## (where the compile stages its own `config.nims`), so a missing marker in
## the refusal cases is the refusal's doing.
##
## No mocks: a real directory tree with real modes, the real compiler, and
## the production compile, probe and helper entry points.

import std/[os, strutils, tempfiles, unittest]

when defined(posix):
  import std/posix

import repro_profile_compile/[compile, helper, platforms]

when defined(posix):
  const ProjectRoot = currentSourcePath().parentDir.parentDir.parentDir.
    parentDir
    ## This reprobuild checkout: the profile compile's source root.

  proc setMode(path: string; mode: int) =
    ## `chmod`, exactly (`setFilePermissions` cannot set the sticky bit).
    doAssert chmod(path.cstring, Mode(mode)) == 0, "chmod " & path

  proc plantConfig(dir, marker: string): string =
    ## A `config.nims` in `dir` that writes `marker` when Nim evaluates it.
    result = dir / "config.nims"
    writeFile(result, "writeFile(" & marker.escape & ", \"evaluated\")\n")
    setMode(result, 0o644)

  proc profileUnder(dir: string): string =
    ## A profile two levels below `dir`, so `dir` is strictly above the
    ## profile's own directory. Its body is irrelevant: Nim evaluates the
    ## configuration chain before it reads the module.
    let profileDir = dir / "home" / "profile"
    createDir(profileDir)
    result = profileDir / "home.nim"
    writeFile(result, "discard\n")

  proc compileIt(profile, scratch: string) =
    discard compileProfileExecutable(profile, scratch / "nimcache",
      scratch / "out" / "home-bin", ProjectRoot)

  template expectRefusal(planted: string; body: untyped) =
    ## `body` raises the refusal, naming the planted file and its mode.
    var message = ""
    try:
      body
    except CatchableError as error:
      message = error.msg
    checkpoint(message)
    check message.contains("refusing to compile the profile")
    check message.contains(planted)
    check message.contains("owned by uid " & $geteuid())
    check message.contains("mode 0")

  suite "a configuration file above the profile that another account can replace is not evaluated":
    var root, marker: string
    setup:
      root = createTempDir("repro-profile-config-trust-", "")
      marker = root / "evaluated.marker"
    teardown:
      setMode(root, 0o700)
      for path in walkDirRec(root, yieldFilter = {pcDir}):
        setMode(path, 0o755)
      removeDir(root)

    test "in a directory any account can write: the profile compile refuses it":
      let shared = root / "shared"
      createDir(shared)
      let planted = plantConfig(shared, marker)
      setMode(shared, 0o777)
      let profile = profileUnder(shared)
      expectRefusal(planted):
        compileIt(profile, root)
      check not fileExists(marker)
      check not fileExists(root / "out" / "home-bin")
      # The staged `config.nims` is removed on the refusal path too.
      check not fileExists(profile.parentDir / "config.nims")

    test "in a directory any account can write: the configuration dump refuses it":
      let shared = root / "shared"
      createDir(shared)
      let planted = plantConfig(shared, marker)
      setMode(shared, 0o777)
      let profile = profileUnder(shared)
      createDir(root / "dump")
      expectRefusal(planted):
        discard resolveProfileNimConfig(resolveProfileNimCompiler(), profile, ProjectRoot,
          root / "dump", nil)
      check not fileExists(marker)

    test "in a directory any account can write: the platform probes refuse it":
      # The refusal propagates: it is not reported as every platform being
      # unevaluated, which is how a failed dump is reported.
      let shared = root / "shared"
      createDir(shared)
      let planted = plantConfig(shared, marker)
      setMode(shared, 0o777)
      let profile = profileUnder(shared)
      expectRefusal(planted):
        discard runProfilePlatformProbes(profile, root / "nimcache",
          ProjectRoot)
      check not fileExists(marker)

    test "a configuration file any account can write is refused by both helpers":
      let parent = root / "parent"
      createDir(parent)
      let planted = plantConfig(parent, marker)
      setMode(planted, 0o666)
      let profile = profileUnder(parent)
      check runProfileCompileHelper(profile, root / "out" / "home-bin",
        root / "nimcache", ProjectRoot) == 1
      check runProfilePlatformProbeHelper(profile, root / "probes.json",
        root / "probe-nimcache", ProjectRoot) == 1
      check not fileExists(marker)
      check not fileExists(root / "out" / "home-bin")
      check not fileExists(root / "probes.json")
      # Refused, not repaired: the file is left exactly as it was found.
      check fileExists(planted)
      check getFilePermissions(planted) == {fpUserRead, fpUserWrite,
        fpGroupRead, fpGroupWrite, fpOthersRead, fpOthersWrite}

    test "control: a trustworthy chain above the profile is evaluated":
      let parent = root / "parent"
      createDir(parent)
      discard plantConfig(parent, marker)
      let profile = profileUnder(parent)
      try:
        compileIt(profile, root)
      except CompileFailure:
        discard
      check fileExists(marker)

    test "control: under a sticky world-writable directory, own files are evaluated":
      # `/tmp`'s shape: any account can create entries, but only an entry's
      # owner can replace it. The profile is written straight into it, so
      # the compile stages its own `config.nims` there, which is admitted.
      let sticky = root / "sticky"
      createDir(sticky)
      discard plantConfig(sticky, marker)
      setMode(sticky, 0o1777)
      let profileDir = sticky / "profile"
      createDir(profileDir)
      setMode(profileDir, 0o1777)
      let profile = profileDir / "home.nim"
      writeFile(profile, "discard\n")
      try:
        compileIt(profile, root)
      except CompileFailure:
        discard
      check fileExists(marker)
      marker.removeFile
      let outcomes = runProfilePlatformProbes(profile, root / "probe-nimcache",
        ProjectRoot)
      check outcomes.len > 0
      check fileExists(marker)
