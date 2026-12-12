## A convention package -- a recipe that declares its members and `uses:`
## but no `build:` block -- is built by its language convention under every
## tool-provisioning mode, a package no convention claims is refused, and
## `repro graph` shows the actions such a package's build runs.
##
## The engine hands a convention package to the shipped standard provider
## (`repro-standard-provider`), which derives the package's action graph from
## its layout, at one of two points. Under an explicit
## `--tool-provisioning=path` it dispatches before any tool identity is
## resolved, and the actions run the caller's PATH. Under every other mode --
## `nix`, `tarball`, `scoop`, `from-source`, and `path` taken from the
## recipe's `defaultToolProvisioning` -- it dispatches after the tools are
## provisioned and their identities resolved, and the actions run the
## provisioned tools. That second dispatch used to exist for `tarball` only:
## under the other modes the build went on to the "no `build:` block, nothing
## to do" return and exited 0 having run nothing, and `repro graph` returned
## at the same check in every mode and printed `actions: []`.
##
## The fixture is the canonical Mode 3 C layout (as in reprobuild-examples
## `c-cpp-mode3/binary-with-library`): a static library `mathlib` and an
## executable `calc` that includes its header, two packages in one
## `repro.nim`, with `depends_on calcPkg: mathlibPkg` in the scanned-deps
## file. The C convention compiles `mathlib/src/add.c`, archives it into
## `libmathlib.a`, compiles `calc/src/calc.c` and links `calc` against the
## archive: four actions.
##
## Cases:
##
##   * `repro graph --tool-provisioning=path --json` lists the four actions
##     and runs none of them. They are lowered with no tool identity, as the
##     explicit-path build runs them, so the graph names none.
##   * Control: `repro build --tool-provisioning=path` builds the outputs
##     without provisioning a tool, as it always did.
##   * Under the recipe's default `path` the graph lists the four actions
##     with the tool identity resolved for them, and the build provisions the
##     tools before it asks the standard provider, then builds the outputs.
##     The compiler comes from the host PATH, which in the dev shell is in
##     the Nix store, so the actions' portable records ask the Nix store
##     resolver: this route crashed (SIGSEGV) in that resolver's prefetch
##     while the prefetch closure had no environment of its own.
##   * Under `nix` each compile and link action runs the compiler the probe
##     realized (its PATH is that compiler's `bin`), and the build provisions
##     the tools before it asks the standard provider, then builds the
##     outputs. The archive action is not claimed: the C convention's `ar` is
##     resolved only from a tarball profile, so under `nix` it runs the `ar`
##     on the caller's PATH.
##   * A `uses: "gcc >=11"` package whose sources are where no convention
##     looks (`source/orphan.c`) is refused with the standard provider's
##     diagnostic, which names the project root and the uses it read: under
##     the flag (the control), under the recipe's default `path`, and under
##     `nix`.
##   * A package with no member and a `devEnv:` block is a development
##     environment, not a convention package: `repro graph` shows it with no
##     action, and a build under the recipe's default asks no convention, as
##     before the second dispatch existed.
##
## The `nix` cases need the host's Nix to realize the project's `gcc` from
## the catalog's pinned nixpkgs. A probe, `repro tool realize gcc
## --tool-provisioning=nix` on a checkout, action cache and store root of its
## own, runs once first. When Nix reports that it could not evaluate, fetch
## or build the pin (or there is no Nix), the `nix` cases are skipped with
## the probe's output as the reason; any other probe failure fails them.
##
## No mocks: the built `repro` and standard provider, the real compiler, Git
## checkouts in fresh temporary directories, a fresh action cache and store
## root per case.

import std/[json, os, osproc, strtabs, strutils, tempfiles, unittest]

from repro_core/process_streams import drainStream
import repro_test_support/binary_cache_route
import repro_test_support/output_drain
import repro_test_support/reasoned_skip

const
  ReprobuildRoot = currentSourcePath().parentDir().parentDir().parentDir()

  LibraryCompile = "ccpp-direct-compile-mathlib-add.c"
  LibraryArchive = "ccpp-direct-archive-mathlib"
  ExecutableCompile = "ccpp-direct-compile-calc-calc.c"
  ExecutableLink = "ccpp-direct-link-calc"
  ConventionActions = [LibraryCompile, LibraryArchive, ExecutableCompile,
    ExecutableLink]
  CompilerActions = [LibraryCompile, ExecutableCompile, ExecutableLink]

  LibraryObjectPath = ".repro/build/mathlib/obj/add.o"
  LibraryArchivePath = ".repro/build/mathlib/libmathlib.a"
  ExecutableObjectPath = ".repro/build/calc/obj/calc.o"
  ExecutablePath = addFileExt(".repro/build/calc/calc", ExeExt)
  ConventionOutputs = [LibraryObjectPath, LibraryArchivePath,
    ExecutableObjectPath, ExecutablePath]

  NoConventionMatched = "no convention matched"

  # The build's progress lines, in the order the dispatch after tool
  # resolution prints them.
  ProvisioningPhase = "repro: provisioning tools"
  IdentityPhase = "repro: resolving tool identities"
  StandardProviderPhase = "repro: refreshing standard provider graph"

  # What `repro tool realize` reports when the host's Nix could not
  # evaluate (or fetch) a selector, or could not build what it names.
  NixCouldNotRealize = ["nix evaluation of the selector", "nix build of "]

type
  Run = object
    code: int
    standardOutput: string
    diagnostics: string

  Scratch = object
    root: string
    actionCacheRoot: string
    storeRoot: string

  NixProbe = object
    realized: string
      ## The store path of the `gcc` the host's Nix realized.
    skipReason: string
      ## Why this host's Nix cannot realize it.
    failure: string
      ## A probe failure that is not Nix's: it fails the `nix` cases.

proc output(run: Run): string =
  run.standardOutput & run.diagnostics

proc reproBinary(): string =
  result = ReprobuildRoot / "build" / "bin" / addFileExt("repro", ExeExt)
  if not fileExists(result):
    raise newException(IOError, "the built `repro` is not at " & result &
      "; build it first (`just build`)")

proc newScratch(prefix: string): Scratch =
  result.root = createTempDir(prefix, "")
  result.actionCacheRoot = result.root / "action-cache"
  result.storeRoot = result.root / "store"
  createDir(result.actionCacheRoot)
  createDir(result.storeRoot)

proc cleanup(scratch: Scratch) =
  if scratch.root.len > 0 and dirExists(scratch.root):
    removeDir(scratch.root)

proc runChecked(cmd, workingDir: string) =
  let res = execCmdEx(cmd, workingDir = workingDir)
  if res.exitCode != 0:
    raise newException(OSError, "`" & cmd & "` failed in " & workingDir &
      " (exit " & $res.exitCode & "):\n" & res.output)

proc commitCheckout(dir: string) =
  ## The engine walks up to the nearest `.git` to find the repository root,
  ## so each fixture is a Git checkout of its own, not a directory of /tmp.
  runChecked("git init -q", dir)
  runChecked("git add -A", dir)
  runChecked("git -c user.email=fixture@example.invalid " &
    "-c user.name=fixture -c commit.gpgsign=false commit -q -m fixture", dir)

proc defaultProvisioningLine(mode: string): string =
  ## The package-body line that sets the recipe's default mode, or none.
  if mode.len == 0: ""
  else: "  defaultToolProvisioning \"" & mode & "\"\n"

proc writeConventionProject(dest: string; defaultProvisioning = "") =
  ## The Mode 3 C layout: `<member>/src`, `<member>/include`, no build file.
  createDir(dest / "mathlib" / "src")
  createDir(dest / "mathlib" / "include" / "mathlib")
  createDir(dest / "calc" / "src")
  writeFile(dest / "mathlib" / "src" / "add.c",
    "#include \"mathlib/add.h\"\n\nint add(int a, int b) {\n" &
    "    return a + b;\n}\n")
  writeFile(dest / "mathlib" / "include" / "mathlib" / "add.h",
    "#ifndef MATHLIB_ADD_H\n#define MATHLIB_ADD_H\n" &
    "int add(int a, int b);\n#endif\n")
  writeFile(dest / "calc" / "src" / "calc.c",
    "#include <stdio.h>\n#include \"mathlib/add.h\"\n\n" &
    "int main(void) {\n    printf(\"2 + 3 = %d\\n\", add(2, 3));\n" &
    "    return 0;\n}\n")
  let default = defaultProvisioningLine(defaultProvisioning)
  writeFile(dest / "repro.nim", "import repro_project_dsl\n\n" &
    "package mathlibPkg:\n" & default &
    "  uses:\n    \"gcc >=11\"\n\n  library mathlib\n\n" &
    "package calcPkg:\n" & default &
    "  uses:\n    \"gcc >=11\"\n\n  executable calc:\n    discard\n\n" &
    "include \"repro.scanned-deps.nim\"\n")
  writeFile(dest / "repro.scanned-deps.nim",
    "# calc/src/calc.c: #include \"mathlib/add.h\"\n" &
    "depends_on calcPkg: mathlibPkg\n")
  commitCheckout(dest)

proc writeUnclaimedProject(dest: string; defaultProvisioning = "") =
  ## A C package that declares an executable and `gcc`, with its one source
  ## where no convention looks: not `src/`, not `orphan/src/`, and no
  ## Makefile, CMakeLists.txt, configure.ac or meson.build beside it.
  createDir(dest / "source")
  writeFile(dest / "source" / "orphan.c",
    "int main(void) {\n    return 0;\n}\n")
  writeFile(dest / "repro.nim", "import repro_project_dsl\n\n" &
    "package orphanPkg:\n" & defaultProvisioningLine(defaultProvisioning) &
    "  uses:\n    \"gcc >=11\"\n\n  executable orphan:\n    discard\n")
  commitCheckout(dest)

proc writeDevEnvProject(dest: string; defaultProvisioning = "") =
  ## A package with no member and a `devEnv:` block: a development
  ## environment for its `uses:`, with nothing for a convention to build.
  createDir(dest)
  writeFile(dest / "repro.nim", "import repro_project_dsl\n\n" &
    "package devPkg:\n" & defaultProvisioningLine(defaultProvisioning) &
    "  uses:\n    \"gcc >=11\"\n\n" &
    "  devEnv:\n    setEnv \"FIXTURE_MODE\", \"dev\"\n")
  commitCheckout(dest)

proc runRepro(scratch: Scratch; project: string; args: openArray[string]):
    Run =
  ## `repro <args>` in `project`, against the scratch store root and action
  ## cache (under each name the engine reads them by, so a caller's own
  ## cannot take precedence), with no RunQuota daemon. Importing
  ## `binary_cache_route` took this process, and so every child, off the
  ## caller's binary cache route. The mode is the case's own (its flag, or
  ## the recipe's default), so the flag's environment variable is not
  ## passed on.
  ##
  ## stdout and stderr are read apart: `repro graph --json` prints its
  ## document on stdout and its diagnostics on stderr, and a diagnostic is
  ## never read as part of the document. stdout is read on a thread of its
  ## own, so neither pipe can fill while the other is read.
  ##
  ## The scratch store root holds no compiler for reprobuild's own recipe
  ## compiles, so the C compiler and the Nim on PATH are named for them
  ## unless the caller already names some, as other integration tests that
  ## start from an empty store do. Those compile the recipe; every action of
  ## the convention runs the toolchain its provisioning mode resolves.
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key != "REPRO_TOOL_PROVISIONING":
      env[key] = value
  env["REPRO_STORE_ROOT"] = scratch.storeRoot
  env["REPROBUILD_STORE_ROOT"] = scratch.storeRoot
  env["REPROBUILD_ACTION_CACHE_ROOT"] = scratch.actionCacheRoot
  env["REPROBUILD_NO_RUNQUOTA"] = "1"
  for (variable, executable) in [("REPRO_BOOTSTRAP_CC", "cc"),
                                 ("REPRO_NIM_COMPILER", "nim")]:
    if not env.hasKey(variable) or env[variable].len == 0:
      env[variable] = findExe(executable, followSymlinks = false)
  let process = startProcess(reproBinary(), workingDir = project,
    args = @args, env = env, options = {})
  let standardOutput = startOutputDrain(process)
  result.diagnostics = drainStream(process.errorStream)
  result.code = process.waitForExit()
  result.standardOutput = standardOutput.collect()
  process.close()

proc build(scratch: Scratch; project: string; provisioning = ""): Run =
  ## `repro build` of `project` under `--tool-provisioning=<provisioning>`,
  ## or, with none, under the mode the recipe declares.
  var args = @["build", "--daemon=off", "--no-runquota"]
  if provisioning.len > 0:
    args.add("--tool-provisioning=" & provisioning)
  args.add("--action-cache-root=" & scratch.actionCacheRoot)
  runRepro(scratch, project, args)

proc graph(scratch: Scratch; project: string; provisioning = ""): Run =
  ## `repro graph --json` of `project`, as `build` chooses its mode.
  var args = @["graph", project]
  if provisioning.len > 0:
    args.add("--tool-provisioning=" & provisioning)
  args.add("--json")
  args.add("--action-cache-root=" & scratch.actionCacheRoot)
  runRepro(scratch, project, args)

var
  nixProbed = false
  nixProbeResult: NixProbe

proc probeNix(): NixProbe =
  ## Whether this host's Nix realizes the fixture's `gcc` under `nix`: the
  ## precondition of the `nix` cases, asked once. The probe has a checkout,
  ## action cache and store root of its own, so no case starts with its
  ## state.
  if nixProbed:
    return nixProbeResult
  nixProbed = true
  if findExe("nix").len == 0:
    nixProbeResult.skipReason = "[host N/A] no `nix` on PATH; the nix " &
      "cases realize the fixture's gcc with the host's Nix"
    return nixProbeResult
  let scratch = newScratch("repro-convention-nix-probe-")
  defer: cleanup(scratch)
  let project = scratch.root / "binary-with-library"
  writeConventionProject(project)
  let probe = runRepro(scratch, project, ["tool", "realize", "gcc",
    "--tool-provisioning=nix"])
  let report = "`repro tool realize gcc --tool-provisioning=nix` exited " &
    $probe.code & ":\n" & probe.output
  if probe.code == 0:
    for line in probe.standardOutput.splitLines:
      if line.strip().len > 0:
        nixProbeResult.realized = line.strip()
    if nixProbeResult.realized.len == 0:
      nixProbeResult.failure = report & "\n(it printed no store path)"
    return nixProbeResult
  for marker in NixCouldNotRealize:
    if marker in probe.output:
      nixProbeResult.skipReason = "[host N/A] this host's Nix cannot " &
        "realize the pinned nixpkgs `gcc` the nix cases need: " & report
      return nixProbeResult
  nixProbeResult.failure = report
  nixProbeResult

proc graphJson(run: Run): JsonNode =
  ## The document `repro graph --json` printed on stdout, or nil when its
  ## stdout is not one JSON document.
  try:
    parseJson(run.standardOutput)
  except ValueError:
    nil

proc actionIds(graph: JsonNode): seq[string] =
  for action in graph{"actions"}.getElems():
    result.add(action{"id"}.getStr())

proc actionNamed(graph: JsonNode; id: string): JsonNode =
  for action in graph{"actions"}.getElems():
    if action{"id"}.getStr() == id:
      return action
  nil

proc pathOf(action: JsonNode): string =
  ## The PATH an action runs with; "" when it sets none.
  for entry in action{"env"}.getElems():
    let assignment = entry.getStr()
    if assignment.startsWith("PATH="):
      return assignment["PATH=".len .. ^1]

proc inOrder(text: string; lines: openArray[string]): bool =
  ## Whether each of `lines` appears in `text`, after the one before it.
  var at = -1
  for line in lines:
    at = text.find(line, at + 1)
    if at < 0:
      return false
  true

proc existingOutputs(project: string): seq[string] =
  for output in ConventionOutputs:
    if fileExists(project / output):
      result.add(output)

proc unbuiltOutputs(project: string): seq[string] =
  ## What a build of the convention fixture left undone: each output that is
  ## missing or empty, and an executable that does not print `2 + 3 = 5`.
  for output in ConventionOutputs:
    if not fileExists(project / output) or getFileSize(project / output) == 0:
      result.add(output & " missing or empty")
  if fileExists(project / ExecutablePath):
    let run = execCmdEx(quoteShell(project / ExecutablePath))
    if run.exitCode != 0 or "2 + 3 = 5" notin run.output:
      result.add(ExecutablePath & " exited " & $run.exitCode & " printing " &
        run.output.strip().escape())

proc conventionRefusal(run: Run; project: string): string =
  ## The line of the standard provider's refusal of `project` in `run`'s
  ## output, from "no convention matched for project root '<root>'" (the
  ## root as given, or with its links resolved) to its end, which lists the
  ## uses the provider read; "" when the output refuses no such root.
  for root in [project, expandFilename(project)]:
    let at = run.output.find(NoConventionMatched & " for project root '" &
      root & "'")
    if at >= 0:
      return run.output[at .. ^1].splitLines()[0]
  ""

suite "a convention package builds in every provisioning mode and graphs":
  test "repro graph lists the convention's compile, archive and link actions without running them":
    let scratch = newScratch("repro-convention-graph-")
    defer: cleanup(scratch)
    let project = scratch.root / "binary-with-library"
    writeConventionProject(project)
    let run = graph(scratch, project, "path")
    checkpoint("repro graph exit " & $run.code & ":\n" & run.output)
    check run.code == 0
    let document = graphJson(run)
    check not document.isNil
    if not document.isNil:
      let ids = actionIds(document)
      checkpoint("graph actions: " & $ids)
      for id in ConventionActions:
        check id in ids
      # An explicit-path build dispatches before it resolves a tool, so its
      # actions name no tool identity, and neither does their graph.
      check document{"toolIdentityPath"}.getStr() == ""
    # Inspection materializes the graph; it never runs the selected actions.
    check existingOutputs(project).len == 0

  test "control: a path build builds the convention's outputs without provisioning a tool":
    let scratch = newScratch("repro-convention-path-")
    defer: cleanup(scratch)
    let project = scratch.root / "binary-with-library"
    writeConventionProject(project)
    let run = build(scratch, project, "path")
    checkpoint("path build exit " & $run.code & ":\n" & run.output)
    check run.code == 0
    let unbuilt = unbuiltOutputs(project)
    checkpoint("left undone: " & $unbuilt)
    check unbuilt.len == 0
    check StandardProviderPhase in run.diagnostics
    check ProvisioningPhase notin run.diagnostics

  test "under the recipe's default path the build provisions the tools, then builds the convention's outputs":
    let scratch = newScratch("repro-convention-default-path-")
    defer: cleanup(scratch)
    let project = scratch.root / "binary-with-library"
    writeConventionProject(project, defaultProvisioning = "path")
    let inspected = graph(scratch, project)
    checkpoint("repro graph exit " & $inspected.code & ":\n" &
      inspected.output)
    check inspected.code == 0
    let document = graphJson(inspected)
    check not document.isNil
    if not document.isNil:
      let ids = actionIds(document)
      checkpoint("graph actions: " & $ids)
      for id in ConventionActions:
        check id in ids
      # Lowered with the tool identity this mode resolves, which the graph
      # names.
      check document{"toolIdentityPath"}.getStr().len > 0
    check existingOutputs(project).len == 0
    let run = build(scratch, project)
    checkpoint("build exit " & $run.code & ":\n" & run.output)
    check run.code == 0
    check inOrder(run.diagnostics,
      [ProvisioningPhase, IdentityPhase, StandardProviderPhase])
    let unbuilt = unbuiltOutputs(project)
    checkpoint("left undone: " & $unbuilt)
    check unbuilt.len == 0

  test "a nix build runs the realized compiler and produces the convention's outputs":
    let nix = probeNix()
    if nix.skipReason.len > 0:
      skip(nix.skipReason)
    elif nix.failure.len > 0:
      checkpoint(nix.failure)
      fail()
    else:
      let scratch = newScratch("repro-convention-nix-")
      defer: cleanup(scratch)
      let project = scratch.root / "binary-with-library"
      writeConventionProject(project)
      let inspected = graph(scratch, project, "nix")
      checkpoint("repro graph exit " & $inspected.code & ":\n" &
        inspected.output)
      check inspected.code == 0
      let document = graphJson(inspected)
      check not document.isNil
      if not document.isNil:
        for id in CompilerActions:
          let action = actionNamed(document, id)
          check not action.isNil
          if not action.isNil:
            checkpoint(id & " runs with PATH=" & pathOf(action) &
              "; Nix realized " & nix.realized)
            check (nix.realized / "bin") in pathOf(action).split(PathSep)
      let run = build(scratch, project, "nix")
      checkpoint("nix build exit " & $run.code & ":\n" & run.output)
      check run.code == 0
      check inOrder(run.diagnostics,
        [ProvisioningPhase, IdentityPhase, StandardProviderPhase])
      let unbuilt = unbuiltOutputs(project)
      checkpoint("left undone: " & $unbuilt)
      check unbuilt.len == 0

  test "control: an unclaimed gcc package is refused under path":
    let scratch = newScratch("repro-convention-unclaimed-path-")
    defer: cleanup(scratch)
    let project = scratch.root / "orphan"
    writeUnclaimedProject(project)
    let run = build(scratch, project, "path")
    checkpoint("path build exit " & $run.code & ":\n" & run.output)
    check run.code != 0
    let refusal = conventionRefusal(run, project)
    check refusal.len > 0
    check "(uses: gcc" in refusal

  test "an unclaimed gcc package is refused under the recipe's default path, not built as nothing":
    let scratch = newScratch("repro-convention-unclaimed-default-")
    defer: cleanup(scratch)
    let project = scratch.root / "orphan"
    writeUnclaimedProject(project, defaultProvisioning = "path")
    let run = build(scratch, project)
    checkpoint("build exit " & $run.code & ":\n" & run.output)
    check run.code != 0
    let refusal = conventionRefusal(run, project)
    check refusal.len > 0
    check "(uses: gcc" in refusal

  test "an unclaimed gcc package is refused under nix, not built as nothing":
    let nix = probeNix()
    if nix.skipReason.len > 0:
      skip(nix.skipReason)
    elif nix.failure.len > 0:
      checkpoint(nix.failure)
      fail()
    else:
      let scratch = newScratch("repro-convention-unclaimed-nix-")
      defer: cleanup(scratch)
      let project = scratch.root / "orphan"
      writeUnclaimedProject(project)
      let run = build(scratch, project, "nix")
      checkpoint("nix build exit " & $run.code & ":\n" & run.output)
      check run.code != 0
      let refusal = conventionRefusal(run, project)
      check refusal.len > 0
      check "(uses: gcc" in refusal

  test "repro graph of a dev-env package with no member asks no convention":
    let scratch = newScratch("repro-convention-devenv-graph-")
    defer: cleanup(scratch)
    let project = scratch.root / "devenv"
    writeDevEnvProject(project)
    let run = graph(scratch, project, "path")
    checkpoint("repro graph exit " & $run.code & ":\n" & run.output)
    check run.code == 0
    check NoConventionMatched notin run.output
    let document = graphJson(run)
    check not document.isNil
    if not document.isNil:
      check document{"actions"}.getElems().len == 0

  test "a dev-env package with no member asks no convention when built under the recipe's default":
    let scratch = newScratch("repro-convention-devenv-build-")
    defer: cleanup(scratch)
    let project = scratch.root / "devenv"
    writeDevEnvProject(project, defaultProvisioning = "path")
    let run = build(scratch, project)
    checkpoint("build exit " & $run.code & ":\n" & run.output)
    check run.code == 0
    check StandardProviderPhase notin run.diagnostics
    check NoConventionMatched notin run.output
