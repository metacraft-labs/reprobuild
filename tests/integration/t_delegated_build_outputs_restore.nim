## A real ``repro build`` of a Maven, .NET, Cabal and Gradle project, then
## the same build after the tool's whole output tree is deleted.
## Build-Engine-And-Scheduler.md §"Outputs a delegated build decides" and
## §"Restoring a delegated build".
##
## What each convention's build edge promises comes from its discovery edge:
## the tool's output tree as an opaque output directory, the main product as
## an obligatory output inside it. With ``--restore-cached-outputs`` the
## engine records the tree whole, so deleting it must bring every file back
## from the cache, byte for byte, without running the tool -- where the S7
## gate admits the record. It does for all four: Gradle's build edge runs in
## a ``GRADLE_USER_HOME`` inside its own scratch directory and reads its
## modules from the dependency fetch's read-only cache
## (Language-Conventions/Kotlin.md §"Dependencies: a fetch edge and an
## isolated user home"), so nothing it writes is left unaccounted for. The
## case also checks that the build wrote nothing in the ambient
## ``GRADLE_USER_HOME``, which the test points at a directory that does not
## exist.
##
## Spawns the built ``repro`` (``build/bin/repro``) and the real tools; a
## case whose toolchain is not on PATH is skipped with its reason. Nothing
## is mocked, apart from the last suite's stand-ins (below). Where the
## monitor loses events in a tool's runtime the edge is never published,
## and only the first build can be checked (see the comment at the check).
## The last suite checks the Maven case's gate against a scratch user
## (``repro_test_support/maven_gate_fixture``: stand-in ``mvn`` and ``javac``
## that are looked up, never run, and exit 97 if they were).

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, json, os, osproc, sequtils, strutils, tables, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_test_support/maven_gate_fixture
import repro_test_support/maven_help_plugin
import repro_test_support/scoped_env
from repro_core/paths import extendedPath

const reproBinary =
  when defined(windows): "build/bin/repro.exe" else: "build/bin/repro"

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / "repro.nim") and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

type
  Outcome = object
    found: bool
    status: string
    cacheDecision: string
    reason: string
    launched: bool
    diagnostics: string

proc readOutcome(reportPath, actionId: string): Outcome =
  let report = parseFile(reportPath)
  for item in report{"actions"}.getElems():
    if item{"id"}.getStr() != actionId:
      continue
    result = Outcome(found: true, status: item{"status"}.getStr(),
      cacheDecision: item{"cacheDecision"}.getStr(),
      reason: item{"reason"}.getStr(), launched: item{"launched"}.getBool())
    result.diagnostics = $item{"evidence"}{"diagnostics"} & " " &
      item{"cachePublishSkipReason"}.getStr()

proc snapshot(tree: string): Table[string, string] =
  ## Every file of `tree` by relative path, with its bytes.
  for path in walkDirRec(tree, yieldFilter = {pcFile, pcLinkToFile}):
    result[relativePath(path, tree).replace('\\', '/')] = readFile(path)

proc writeProject(root: string; files: openArray[(string, string)]) =
  for (relative, content) in files:
    createDir(parentDir(root / relative))
    writeFile(root / relative, content)

proc reproNim(packageName, uses, member: string): string =
  "import repro_project_dsl\npackage " & packageName & ":\n  uses:\n" & uses &
    "\n  executable " & member & ":\n    discard\n"

proc tool(argv: seq[string]; cwd: string) =
  let res = execCmdEx(argv.quoteShellCommand(), workingDir = cwd)
  checkpoint argv.quoteShellCommand() & "\n" & res.output
  require res.exitCode == 0

const JavaHello = "package com.example;\npublic class Hello {\n" &
  "  public static void main(String[] args) { System.out.println(\"hello\"); }\n}\n"

type Case = object
  name: string
  missing: string            ## why this case cannot run here, or ""
  buildId: string            ## the convention's build edge
  tree: string               ## relative: the tool's output tree
  product: string            ## relative: the obligatory main product
  restorable: bool           ## whether S7 admits the record
  privateHome: bool          ## run the case under a HOME of its own
  setup: proc (root: string) {.closure.}

proc mavenMissing(): string =
  ## "" when the Maven case can run here, else why not. The convention runs
  ## Maven OFFLINE and its output discovery runs the pinned
  ## ``maven-help-plugin`` (java_maven.nim), so the plugin has to be usable
  ## from the local repository already. That is the gate every offline Maven
  ## test shares (repro_test_support/maven_help_plugin), as
  ## ``libs/repro_standard_provider/tests/test_delegated_build_outputs.nim``'s
  ## ``mavenReady`` does. Without it the first build fails before anything
  ## this file checks has happened.
  mavenOfflineMissing()

proc cases(): seq[Case] =
  result.add(Case(name: "maven", buildId: "java-maven-package",
    tree: "target", product: "target/hello-1.0.jar", restorable: true,
    missing: mavenMissing(),
    setup: proc (root: string) =
      writeProject(root, [
        ("pom.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" &
          "<project xmlns=\"http://maven.apache.org/POM/4.0.0\">\n" &
          "  <modelVersion>4.0.0</modelVersion>\n" &
          "  <groupId>com.example</groupId>\n  <artifactId>hello</artifactId>\n" &
          "  <version>1.0</version>\n  <properties>\n" &
          "    <maven.compiler.release>17</maven.compiler.release>\n" &
          "    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>\n" &
          "  </properties>\n</project>\n"),
        ("src/main/java/com/example/Hello.java", JavaHello),
        ("reprobuild.nim", reproNim("mavenRestore",
          "    \"java >=17\"\n    \"mvn >=3.9\"\n", "hello"))])))
  result.add(Case(name: "dotnet", buildId: "csharp-dotnet-build",
    tree: "bin/Release/net8.0", product: "bin/Release/net8.0/hello.dll",
    restorable: true,
    missing: (if findExe("dotnet").len == 0: "dotnet not on PATH" else: ""),
    setup: proc (root: string) =
      writeProject(root, [
        ("hello.csproj", "<Project Sdk=\"Microsoft.NET.Sdk\">\n" &
          "  <PropertyGroup>\n    <OutputType>Exe</OutputType>\n" &
          "    <TargetFramework>net8.0</TargetFramework>\n" &
          "    <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>\n" &
          "  </PropertyGroup>\n</Project>\n"),
        ("Program.cs", "System.Console.WriteLine(\"hello\");\n"),
        ("reprobuild.nim", reproNim("dotnetRestore",
          "    \"dotnet >=8\"\n", "hello"))])
      putEnv("DOTNET_CLI_TELEMETRY_OPTOUT", "1")
      tool(@["dotnet", "restore", root / "hello.csproj", "--use-lock-file"], root)))
  # The convention assumes a Cabal store that already exists
  # (haskell_cabal.nim, "Honest scope"). The first `cabal` build under a HOME
  # whose store does not exist yet creates `~/.local/state/cabal/store/
  # ghc-<version>-<abi>/package.db`, paths no declared output accounts for,
  # so S7 withholds that build's payloads and nothing can be restored: the
  # case passed on a host whose store an earlier build had made, and failed
  # on a runner whose HOME had none. So it runs under a HOME of its own,
  # whose store a throwaway build of the same package creates first -- what
  # the convention's precondition says, made true here instead of assumed.
  const cabalFiles = [
    ("hello.cabal", "cabal-version: 2.4\nname: hello\nversion: 1.0\n" &
      "build-type: Simple\n\nexecutable hello\n  main-is: Main.hs\n" &
      "  hs-source-dirs: app\n  build-depends: base\n" &
      "  default-language: Haskell2010\n"),
    ("app/Main.hs", "main :: IO ()\nmain = putStrLn \"hello\"\n")]
  result.add(Case(name: "cabal", buildId: "haskell-cabal-build",
    tree: "dist-newstyle", product: "", restorable: true, privateHome: true,
    missing: (if findExe("cabal").len == 0 or findExe("ghc").len == 0:
      "cabal or ghc not on PATH" else: ""),
    setup: proc (root: string) =
      let warm = root.parentDir / "cabal-store-warm-up"
      writeProject(warm, cabalFiles)
      tool(@["cabal", "v2-build", "--offline"], warm)
      writeProject(root, cabalFiles)
      writeProject(root, [
        ("reprobuild.nim", reproNim("cabalRestore",
          "    \"ghc >=9\"\n    \"cabal >=3.10\"\n", "hello"))])))
  result.add(Case(name: "gradle", buildId: "kotlin-gradle-build",
    tree: "build", product: "build/libs/hello-1.0.jar", restorable: true,
    missing: (if findExe("gradle").len == 0 or findExe("javac").len == 0:
      "gradle or javac not on PATH" else: ""),
    setup: proc (root: string) =
      writeProject(root, [
        ("settings.gradle.kts", "rootProject.name = \"hello\"\n"),
        ("build.gradle.kts", "plugins { java }\nversion = \"1.0\"\n"),
        ("src/main/java/com/example/Hello.java", JavaHello),
        ("reprobuild.nim", reproNim("gradleRestore",
          "    \"java >=17\"\n    \"gradle >=8\"\n", "hello"))])))

suite "a delegated build's output tree is restored from the cache":
  let repoRoot = findRepoRoot()
  let repro = repoRoot / reproBinary
  for testCase in cases():
    test "restore after deleting the output tree: " & testCase.name:
      if not fileExists(repro):
        skip("repro binary not built: " & repro)
      elif testCase.missing.len > 0:
        skip(testCase.missing)
      else:
        let scratch = createTempDir("repro-delegated-restore-" & testCase.name & "-", "")
        # Extended-length: Gradle's compiled build-script accessors in the
        # edge's user home nest past Windows' MAX_PATH, and a plain
        # ``removeDir`` lists them but cannot delete them.
        defer: removeDir(extendedPath(scratch))
        let project = scratch / "project"
        createDir(project)
        let hadHome = existsEnv("HOME")
        let previousHome = getEnv("HOME")
        if testCase.privateHome:
          createDir(scratch / "home")
          putEnv("HOME", scratch / "home")
        defer:
          if testCase.privateHome:
            if hadHome: putEnv("HOME", previousHome)
            else: delEnv("HOME")
        testCase.setup(project)
        # Gradle must not fall back to the ambient user home: point it at a
        # path that does not exist, and require that it still does not.
        let ambientGradleHome = scratch / "ambient-gradle-user-home"
        let hadGradleHome = existsEnv("GRADLE_USER_HOME")
        let previousGradleHome = getEnv("GRADLE_USER_HOME")
        putEnv("GRADLE_USER_HOME", ambientGradleHome)
        defer:
          if hadGradleHome: putEnv("GRADLE_USER_HOME", previousGradleHome)
          else: delEnv("GRADLE_USER_HOME")
        proc build(label: string): Outcome =
          let report = scratch / (label & ".json")
          let res = execCmdEx(@[repro, "build", "--tool-provisioning=path",
            "--daemon=off", "--no-runquota", "--log=quiet", "--progress=quiet",
            "--measure=none", "--restore-cached-outputs",
            "--action-cache-root=" & (scratch / "cache"),
            "--write-report=" & report].quoteShellCommand(),
            workingDir = project)
          checkpoint label & ": " & res.output
          require res.exitCode == 0
          result = readOutcome(report, testCase.buildId)
          checkpoint label & ": " & $result
          require result.found

        let first = build("first")
        check first.status == "asSucceeded"
        check not dirExists(ambientGradleHome)
        let tree = project / testCase.tree
        require dirExists(tree)
        if testCase.product.len > 0:
          check fileExists(project / testCase.product)
        let before = snapshot(tree)
        check before.len > 0
        # The cache can restore only an edge it published, and a monitored
        # edge whose capture lost events is never published (spec
        # Monitor-Loss-Path-Invalidation.md). That is every edge of these
        # tools on Windows (reprobuild-pm issue 2026-10-27-no-monitored-c-cpp-
        # link-edge-is-published-on-windows.md), and on Linux the JVM's and
        # the .NET runtime's: their JITs map anonymous executable memory and
        # issue raw syscalls the monitor cannot follow (the class of
        # 2026-10-07-isonim-tailwind-frozen-monitor-mprotect-and-raw-syscall-
        # loss.md). Such an edge re-runs on every build, and this case then
        # stops at what the first build showed: the discovered outputs were
        # obligatory and produced.
        let unpublished = defined(windows) or
          "monitor loss" in first.diagnostics or
          "monitor-loss" in first.diagnostics
        if unpublished:
          skip("restore not exercised: the edge was not published " &
            "(monitor loss): " & first.diagnostics[0 ..< min(400, first.diagnostics.len)])
        else:
          let unchanged = build("unchanged")
          check not unchanged.launched

          removeDir(tree)
          let after = build("after-delete")
          if testCase.restorable:
            check after.status == "asCacheHit"
            check after.reason == "restored"
            check not after.launched
            # The whole tree, byte for byte: products, intermediates and the
            # tool's own incremental state.
            let restored = snapshot(tree)
            var names = toSeq(before.keys)
            names.sort()
            var restoredNames = toSeq(restored.keys)
            restoredNames.sort()
            check restoredNames == names
            for name in names:
              if restored.getOrDefault(name) != before[name]:
                checkpoint "differs after restore: " & name
                fail()
          else:
            # S7 withheld the payloads: the tool runs again and rebuilds it.
            check after.launched
            check after.status == "asSucceeded"
            check "withheld" in after.diagnostics or
              "payload" in after.diagnostics
            check dirExists(tree)
            if testCase.product.len > 0:
              check fileExists(project / testCase.product)

suite "the Maven case's gate needs the pinned plugin's jar":
  ## Against a scratch user (repro_test_support/maven_gate_fixture), so the
  ## host's own Maven and local repository play no part.
  proc gateFor(withJar: bool): string =
    let root = createTempDir("repro-maven-gate-", "")
    defer: removeDir(root)
    let user = mavenGateUser(root, "3.5.1", withJar)
    let env {.used.} = scopedEnv([("HOME", user.home),
      ("USERPROFILE", user.home), ("PATH", user.path)])
    mavenMissing()

  test "the plugin's failure markers alone do not let the Maven case run":
    let why = gateFor(withJar = false)
    check "maven-help-plugin-3.5.1.jar is missing" in why
    check "warm it once online" in why

  test "CONTROL: the plugin's jar lets the Maven case run":
    check gateFor(withJar = true) == ""
