## A package build writes the shell completion files of every executable whose
## `repro.nim` declaration has a `cli:` section, from the description and the
## built binary's Executable Protocol Note, without running the executable.
##
## The fixture package (`tests/fixtures/cs_m14_completion_files`, copied to a
## scratch directory so it is a project outside this tree) builds three
## programs with `nim.c`, each instantiating its `cli:` section through the
## `<name>CliDescription` template of the thin `repro.nim`:
##
## * `csm14-describe`, with nim-entrypoints' `describeProgram`, built with
##   `main` and the self-description entries enabled
##   (`-d:entrypoint=main,complete,completion,help-json,config-schema`);
## * `csm14-entries`, with nim-entrypoints' `main:` but no `describeProgram`;
## * `csm14-plain`, without nim-entrypoints.
##
## Each case runs the real `repro build` on it and reads the build report and
## the tree:
##
##   1. `csm14-describe`'s note lists `complete-request/1` and the other two
##      list no completion protocol (read here with nim-exec-protocols' own
##      reader); each program's completion edge
##      (`<compile id>.completion-files`) wrote
##      `build/completions/<program>/{<program>.bash,_<program>,
##      <program>.fish,<program>.ps1}`; `csm14-describe`'s call
##      `--exec-protocol=complete-request/1`, the others' clispec's
##      `__complete`; each file is byte-equal to what the binary itself
##      prints for that shell (`--exec-protocol=completion-script/1 <shell>`
##      for `csm14-describe`, the program's own `completionScript` for the
##      others), on this host; the edge declares the binary as its input; a
##      second build serves every completion edge from the cache;
##   2. with `csm14-describe`'s link replaced by a script that links the
##      compile's objects into one relocatable object where the binary goes
##      (it carries the program's note, but nothing can run it, the way a
##      binary for another machine cannot run on the build host), the build
##      still writes its four files, byte-equal to those of a project whose
##      `csm14-describe` is a real program; then, with `describeProgram`
##      removed from the program and its build back to `main` alone, its
##      note lists no `complete-request/1` and the edge reruns: its files now
##      call `__complete`.
##
## Case 2 is what shows the edge never RUNS the binary: the binary there
## cannot be run, so an edge that ran it would fail or write other files.
## Reading it is the edge's job (case 1 checks that the binary is its
## declared input).
##
## Negative control (case 3): the same package with `csm14-describe`'s `cli:`
## section removed (its program then has no description, but still uses
## nim-entrypoints' `main:`) has no completion edge for it and writes no
## completion files for it; the other two keep theirs.
##
## Case 4: a second Nim compile writing a file named `csm14-plain` (in
## another directory) makes the build fail before anything runs, naming both
## compiles, since the two would write one set of files. Within one package
## the DSL's implicit-target rule (one target name per file basename) refuses
## it first; the provider's own refusal of two compiles of one `cli:`
## executable stands behind it for a compile that registers no implicit
## target.
##
## clispec, nim-entrypoints and nim-exec-protocols (which nim-entrypoints
## imports) are found as this repository's `config.nims` finds them (the
## `../nim-cli-spec`, `../nim-entrypoints` and `../nim-exec-protocols`
## checkouts, else `$CLI_SPEC_SRC`, `$ENTRYPOINTS_SRC` and
## `$EXEC_PROTOCOLS_SRC`; `REPRO_SIBLING_POLICY=pin` takes the variables even
## when the checkouts exist).
##
## MOCKS: none. The real `repro` of this build compiles the fixture's recipe
## and the programs with the real Nim, and runs the real
## `repro-completion-files` under the io monitor. Case 2's linker is a
## shell script (`tools/link-text.sh`) that links a relocatable object with
## the host's C compiler: the binary the build host cannot run is what that
## case varies, and no cross toolchain is assumed on the host.

import std/[json, os, strtabs, strutils, tempfiles, unittest]

import exec_protocols/reader

import repro_test_support
import repro_test_support/process_fixtures

const
  FixtureDir = ReprobuildRepoRoot / "tests" / "fixtures" /
    "cs_m14_completion_files"
  Programs = ["csm14-describe", "csm14-entries", "csm14-plain"]
  Describe = "csm14-describe"
  Shells = ["bash", "zsh", "fish", "powershell"]
  DescribeEntry = "--exec-protocol=complete-request/1"
  DescribeEntries = "main,complete,completion,help-json,config-schema"
    ## The entries `csm14-describe`'s build enables: nim-entrypoints builds
    ## `main` alone by default.
  ClispecEntry = "__complete"
  DescribeCli = """    cli:
      help "The fixture's program that describes itself"
      flag jobs is int, default = 2, help = "How many jobs to run"
      subcmd "greet", help = "Print a greeting":
        pos who is string, help = "Whom to greet"
"""
  DescribeProgramLine = "  describeProgram(Csm14Describe)\n"
  BuildLoopEnd = "        actionId = \"csm14.compile.\" & program)\n"
  DuplicateCompile = """    discard nim.c(
      source = "src/csm14_plain.nim",
      binary = "build/other/csm14-plain",
      paths = @[ClispecSrc, EntrypointsSrc, ExecProtocolsSrc, ReproDslSrc],
      nimcache = "build/nimcache/csm14-plain-other",
      skipUserCfg = true,
      actionId = "csm14.compile.csm14-plain-other")
"""

proc siblingSrc(sibling, variable, marker: string): string =
  ## A sibling's `src/`, as this repository's `config.nims` finds it: the
  ## `../<sibling>` checkout, else `$<variable>`, and `$<variable>` first
  ## under `REPRO_SIBLING_POLICY=pin`.
  let pinned = getEnv(variable)
  if getEnv("REPRO_SIBLING_POLICY") == "pin" and pinned.len > 0:
    return pinned
  let checkout = ReprobuildRepoRoot.parentDir / sibling / "src"
  if fileExists(checkout / marker):
    return checkout
  pinned

proc fileName(shell, program: string): string =
  ## The completion file of `shell` for `program`, as reprobuild's own
  ## release names its scripts.
  case shell
  of "bash": program & ".bash"
  of "zsh": "_" & program
  of "fish": program & ".fish"
  else: program & ".ps1"

type Project = object
  scratch: string
  root: string
  reportDir: string

proc completionDir(p: Project; program: string): string =
  p.root / "build" / "completions" / program

proc binary(p: Project; program: string): string =
  p.root / "build" / "bin" / addFileExt(program, ExeExt)

proc completionId(program: string): string =
  "csm14.compile." & program & ".completion-files"

proc projectWith(describeCli = true; textLink = false;
                 duplicate = false): Project =
  ## A scratch copy of the fixture with its placeholders filled in; without
  ## `describeCli`, `csm14-describe`'s `cli:` section is removed and its
  ## build enables `main` alone; with `textLink`, `csm14-describe`'s link
  ## writes a relocatable object; with `duplicate`, a second compile writes
  ## `build/other/csm14-plain`.
  let clispec = siblingSrc("nim-cli-spec", "CLI_SPEC_SRC", "clispec.nim")
  let entrypoints = siblingSrc("nim-entrypoints", "ENTRYPOINTS_SRC",
    "entrypoints.nim")
  doAssert fileExists(clispec / "clispec.nim"), "nim-cli-spec not found: " &
    "no ../nim-cli-spec beside this checkout and no $CLI_SPEC_SRC"
  doAssert fileExists(entrypoints / "entrypoints" / "describe.nim"),
    "nim-entrypoints not found: no ../nim-entrypoints beside this checkout " &
    "and no $ENTRYPOINTS_SRC"
  let execProtocols = siblingSrc("nim-exec-protocols", "EXEC_PROTOCOLS_SRC",
    "exec_protocols" / "ids.nim")
  doAssert fileExists(execProtocols / "exec_protocols" / "ids.nim"),
    "nim-exec-protocols not found: no ../nim-exec-protocols beside this " &
    "checkout and no $EXEC_PROTOCOLS_SRC"
  result.scratch = expandFilename(createTempDir("cs-m14-completion-", ""))
  releaseDirAtProcessExit(result.scratch)
  result.root = result.scratch / "project"
  result.reportDir = result.scratch / "reports"
  createDir(result.root / "src")
  createDir(result.reportDir)
  let backend = when defined(macosx): "clang" else: "gcc"
  var recipe = readFile(FixtureDir / "repro.nim")
    .replace("__CLISPEC_SRC__", clispec)
    .replace("__ENTRYPOINTS_SRC__", entrypoints)
    .replace("__EXEC_PROTOCOLS_SRC__", execProtocols)
    .replace("__REPRO_DSL_SRC__",
      ReprobuildRepoRoot / "libs" / "repro_project_dsl" / "src")
    .replace("__NATIVE_BACKEND__", backend)
    .replace("__DESCRIBE_LINKER__",
      if textLink: result.root / "tools" / "link-text.sh" else: "")
    .replace("__DESCRIBE_ENTRIES__", if describeCli: DescribeEntries else: "")
  doAssert DescribeCli in recipe
  if not describeCli:
    recipe = recipe.replace(DescribeCli, "")
  if duplicate:
    doAssert BuildLoopEnd in recipe
    recipe = recipe.replace(BuildLoopEnd, BuildLoopEnd & DuplicateCompile)
  writeFile(result.root / "repro.nim", recipe)
  for kind, path in walkDir(FixtureDir / "src"):
    if kind == pcFile:
      copyFile(path, result.root / "src" / path.extractFilename)
  createDir(result.root / "tools")
  let linker = result.root / "tools" / "link-text.sh"
  copyFile(FixtureDir / "tools" / "link-text.sh", linker)
  setFilePermissions(linker, {fpUserRead, fpUserWrite, fpUserExec})

proc reproBuild(p: Project; label: string; selectors: openArray[string] = []):
    tuple[code: int; report: JsonNode; output: string] =
  ## `repro build [selectors]` in the project, with this checkout's `repro`
  ## and DSL, and the report it writes.
  let repoRoot = ReprobuildRepoRoot
  let reproBin = requireBinary(reproBinaryPath(repoRoot),
    "reprobuild.apps.repro")
  discard requireBinary(repoRoot / "build" / "bin" /
    addFileExt("repro-completion-files", ExeExt),
    "reprobuild.apps.repro-completion-files")
  let shim = requireBinary(monitorShimPath(repoRoot),
    "reprobuild.test_fixtures.monitor_shim")
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  env["REPROBUILD_REPO_ROOT"] = repoRoot
  env["REPROBUILD_LIBS_DIR"] = repoRoot / "libs"
  env["REPRO_MONITOR_SHIM_LIB"] = shim
  env.del("LD_PRELOAD")
  let reportPath = p.reportDir / (label & ".json")
  var args = @["build", "--daemon=off", "--tool-provisioning=path",
    "--no-runquota", "--progress=quiet",
    "--work-root=" & (p.scratch / "work"),
    "--action-cache-root=" & (p.scratch / "cache"),
    "--write-report=" & reportPath]
  args.add(@selectors)
  let run = runProgramSplit(reproBin, args, p.root, env)
  checkpoint("repro " & args.join(" ") & " -> exit " & $run.code)
  if run.code != 0:
    checkpoint(run.stdout & run.stderr)
  result.code = run.code
  result.output = run.stdout & run.stderr
  result.report =
    if fileExists(reportPath): parseFile(reportPath) else: newJNull()

proc action(report: JsonNode; id: string): JsonNode =
  if report.kind == JObject:
    for entry in report{"actions"}:
      if entry{"id"}.getStr() == id:
        return entry
  newJNull()

proc evidencePaths(entry: JsonNode; channel: string): seq[string] =
  for path in entry{"evidence"}{channel}:
    result.add(path.getStr())

proc names(paths: openArray[string]; tail: string): bool =
  ## Whether a path in `paths` ends with `tail` (a path below the project).
  for path in paths:
    if path.replace('\\', '/').endsWith("/" & tail):
      return true
  false

proc listsCompleteRequest(p: Project; program: string): bool =
  ## Whether `program`'s built binary's note lists `complete-request/1`.
  readExecProtocols(p.binary(program)).answers("complete-request/1")

proc printedScript(p: Project; program, shell: string): string =
  ## What `program`'s binary prints as its completion script for `shell`.
  let args =
    if program == Describe:
      @["--exec-protocol=completion-script/1", shell]
    else: @["--printCompletion=" & shell]
  let run = runProgramSplit(p.binary(program), args, p.root,
    newStringTable(modeCaseSensitive))
  checkpoint(program & " " & args.join(" ") & " -> exit " & $run.code &
    " " & run.stderr)
  doAssert run.code == 0
  run.stdout

proc checkFiles(p: Project; program, entry: string) =
  ## `program`'s four files exist, each calls `entry` and not the other
  ## word.
  let other = if entry == DescribeEntry: ClispecEntry else: DescribeEntry
  for shell in Shells:
    let path = p.completionDir(program) / fileName(shell, program)
    checkpoint(path)
    check fileExists(path)
    if fileExists(path):
      let text = readFile(path)
      check entry in text
      check other notin text
      check program in text

suite "test_cs_m14_package_build_generates_completion_files":

  test "each cli: executable gets four files from its description":
    let p = projectWith()
    let first = p.reproBuild("first")
    check first.code == 0

    # The notes the edges read: only `csm14-describe`, built with its
    # `complete` entry, lists the completion request.
    check p.listsCompleteRequest(Describe)
    check not p.listsCompleteRequest("csm14-entries")
    check not p.listsCompleteRequest("csm14-plain")

    p.checkFiles(Describe, DescribeEntry)
    p.checkFiles("csm14-entries", ClispecEntry)
    p.checkFiles("csm14-plain", ClispecEntry)

    for program in Programs:
      # Byte-equal, on this host, to what the binary prints.
      for shell in Shells:
        let path = p.completionDir(program) / fileName(shell, program)
        checkpoint(program & " " & shell)
        check fileExists(path) and
          readFile(path) == p.printedScript(program, shell)
      let edge = first.report.action(completionId(program))
      checkpoint(program & " edge: " & $edge)
      check edge{"status"}.getStr() == "asSucceeded"
      check edge{"launched"}.getBool()
      # The binary is the edge's declared input: its note is what the edge
      # reads (case 2 shows that it never runs it).
      let binaryTail = "build/bin/" & addFileExt(program, ExeExt)
      checkpoint("declaredInputs: " & $edge.evidencePaths("declaredInputs"))
      check edge.evidencePaths("declaredInputs").names(binaryTail)

    # Nothing changed: every completion edge is served from the cache.
    let second = p.reproBuild("second")
    check second.code == 0
    for program in Programs:
      let edge = second.report.action(completionId(program))
      checkpoint(program & " second: " & $edge)
      check edge{"status"}.getStr() in ["asUpToDate", "asCacheHit"]
      check not edge{"launched"}.getBool(true)

  test "the edge runs no binary, and follows the binary's note":
    # A project whose `csm14-describe` is a real program: the files it
    # should get.
    let real = projectWith()
    check real.reproBuild("real").code == 0
    var expected: seq[string]
    for shell in Shells:
      expected.add(real.printedScript(Describe, shell))
    # The same project, with a binary that cannot run: a relocatable
    # object, which carries the program's note but no loader runs.
    let p = projectWith(textLink = true)
    let built = p.reproBuild("text-binary")
    check built.code == 0
    check fpUserExec notin getFilePermissions(p.binary(Describe))
    when defined(linux):
      let image = readFile(p.binary(Describe))
      # ELF, of type ET_REL (1): an object, not an executable.
      check image.startsWith("\x7fELF") and image.len > 17 and
        uint8(image[16]) == 1'u8
    check p.listsCompleteRequest(Describe)
    let edge = built.report.action(completionId(Describe))
    checkpoint("text-binary edge: " & $edge)
    check edge{"status"}.getStr() == "asSucceeded"
    check edge{"launched"}.getBool()
    for i, shell in Shells:
      let path = p.completionDir(Describe) / fileName(shell, Describe)
      checkpoint(path)
      check fileExists(path) and readFile(path) == expected[i]

    # Without `describeProgram`, and built with `main` alone, the binary's
    # note lists no `complete-request/1`, and the edge, keyed on the binary,
    # writes `__complete` files.
    let source = real.root / "src" / "csm14_describe.nim"
    let program = readFile(source)
    doAssert DescribeProgramLine in program
    writeFile(source, program.replace(DescribeProgramLine, ""))
    let recipePath = real.root / "repro.nim"
    let recipe = readFile(recipePath)
    let entriesConst = "DescribeEntries = \"" & DescribeEntries & "\""
    doAssert entriesConst in recipe
    writeFile(recipePath, recipe.replace(entriesConst,
      "DescribeEntries = \"\""))
    let edited = real.reproBuild("no-describe")
    check edited.code == 0
    check not real.listsCompleteRequest(Describe)
    let rerun = edited.report.action(completionId(Describe))
    checkpoint("no-describe edge: " & $rerun)
    check rerun{"launched"}.getBool()
    real.checkFiles(Describe, ClispecEntry)

  test "negative control: without a cli: section there is no edge and no file":
    let p = projectWith(describeCli = false)
    let built = p.reproBuild("no-cli")
    check built.code == 0
    check built.report.action("csm14.compile." & Describe){"status"}.getStr() ==
      "asSucceeded"
    check built.report.action(completionId(Describe)).kind == JNull
    check not dirExists(p.completionDir(Describe))
    # Control: the other two still get theirs.
    p.checkFiles("csm14-entries", ClispecEntry)
    p.checkFiles("csm14-plain", ClispecEntry)

  test "two compiles of one cli: executable are refused, naming both":
    let p = projectWith(duplicate = true)
    let built = p.reproBuild("duplicate")
    check built.code != 0
    check "'csm14.compile.csm14-plain'" in built.output or
      "csm14.compile.csm14-plain," in built.output
    check "csm14.compile.csm14-plain-other" in built.output
    # Refused while the graph is built: nothing ran, nothing was written.
    check not dirExists(p.completionDir("csm14-plain"))
    check not fileExists(p.binary("csm14-plain"))
