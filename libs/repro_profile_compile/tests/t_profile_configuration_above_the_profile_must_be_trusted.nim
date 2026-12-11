## A home-profile compile refuses a configuration file above or beside the
## profile that another account wrote or can replace -- the rule the recipe
## compiles apply (`requireTrustedRecipeConfiguration`, in
## `repro_core/nim_configuration_trust`) -- and reads no configuration file
## above the profile's own directory, nor this user's Nim configuration.
##
## Three compiles have a profile as Nim's main module: the profile compile
## (`compileProfileExecutable`, the compile edge's body), the configuration
## dump (`resolveProfileNimConfig`) and the per-platform `nim check` probes
## (`runProfilePlatformProbes`). Each passes `ProfileConfigSkipFlags`, so Nim
## evaluates only the profile's own directory's configuration (where the
## compile stages a `config.nims` that includes this checkout's). A
## replaceable configuration file above the profile is still refused: the
## directory that holds it can hold a replacement for the profile as well.
## Each case plants configuration files that write a marker file when Nim
## evaluates them, so the test observes the evaluation itself rather than a
## proxy for it.
##
## An account other than this one cannot be created without privilege, so
## the directly observable cases are the ones this user can stage: a
## configuration file in a directory any account can write (and that is not
## sticky), and one any account can write itself. The other-account cases are
## covered against the shared pure decision (`recipeConfigEntryRefusal`) in
## `libs/repro_interface_artifacts/tests/t_recipe_configuration_trust_decision.nim`.
## The positive controls show that the profile's own configuration IS
## evaluated, including for a profile written straight into a sticky
## world-writable directory such as `/tmp` (where the compile stages its own
## `config.nims`), so a missing marker is the refusal's or the flags' doing.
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

  proc plantProjectScript(profile, marker: string): string =
    ## The profile's own `<name>.nims`, beside it, that writes `marker` when
    ## Nim evaluates it.
    result = profile.changeFileExt("nims")
    writeFile(result, "writeFile(" & marker.escape & ", \"evaluated\")\n")
    setMode(result, 0o644)

  proc plantUserConfig(root, marker: string): string =
    ## A `config.nims` in the Nim configuration directory of a stand-in
    ## `XDG_CONFIG_HOME`, which the compiles below inherit.
    let dir = root / "xdg" / "nim"
    createDir(dir)
    result = plantConfig(dir, marker)
    putEnv("XDG_CONFIG_HOME", root / "xdg")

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

    test "control: the profile's own configuration is evaluated, none above it or of this user":
      let parent = root / "parent"
      createDir(parent)
      discard plantConfig(parent, marker)
      let profile = profileUnder(parent)
      let own = root / "own.marker"
      discard plantProjectScript(profile, own)
      let userMarker = root / "user.marker"
      let savedXdg = getEnv("XDG_CONFIG_HOME")
      let hadXdg = existsEnv("XDG_CONFIG_HOME")
      discard plantUserConfig(root, userMarker)
      try:
        try:
          compileIt(profile, root)
        except CompileFailure:
          discard
        check fileExists(own)
        check not fileExists(marker)
        check not fileExists(userMarker)
        own.removeFile
        createDir(root / "dump")
        discard resolveProfileNimConfig(resolveProfileNimCompiler(), profile,
          ProjectRoot, root / "dump", nil)
        check fileExists(own)
        check not fileExists(marker)
        check not fileExists(userMarker)
      finally:
        if hadXdg: putEnv("XDG_CONFIG_HOME", savedXdg)
        else: delEnv("XDG_CONFIG_HOME")

    test "control: under a sticky world-writable directory, own files are evaluated":
      # `/tmp`'s shape: any account can create entries, but only an entry's
      # owner can replace it. The profile is written straight into it, so
      # the compile stages its own `config.nims` there, which is admitted,
      # and evaluates the profile's own `home.nims`; the `config.nims` in the
      # sticky directory above it is not read.
      let sticky = root / "sticky"
      createDir(sticky)
      discard plantConfig(sticky, marker)
      setMode(sticky, 0o1777)
      let profileDir = sticky / "profile"
      createDir(profileDir)
      setMode(profileDir, 0o1777)
      let profile = profileDir / "home.nim"
      writeFile(profile, "discard\n")
      let own = root / "own.marker"
      discard plantProjectScript(profile, own)
      try:
        compileIt(profile, root)
      except CompileFailure:
        discard
      check fileExists(own)
      check not fileExists(marker)
      own.removeFile
      let outcomes = runProfilePlatformProbes(profile, root / "probe-nimcache",
        ProjectRoot)
      check outcomes.len > 0
      check fileExists(own)
      check not fileExists(marker)

suite "every Nim run over a profile skips the configuration above it and the user's":
  test "the compile's and each platform probe's command lines carry the skip flags":
    # `nim check` does not run a parent `config.nims`'s `writeFile`, so the
    # marker files above cannot show what the probes read; their command
    # lines can. The configuration dump is shown by the first control.
    let compileArgv = profileCompileArgv("nim", "/profile/home.nim",
      "/nimcache", "/out/home-bin", "/repo")
    for flag in ["--skipParentCfg", "--skipUserCfg"]:
      check flag in compileArgv
      for t in ProfileTargetPlatforms:
        check flag in profileProbeArgv("nim", "/profile/home.nim",
          "/nimcache", ProfileNimConfig(), t)
