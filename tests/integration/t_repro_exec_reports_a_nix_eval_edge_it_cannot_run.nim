## `repro exec` REFUSES A NIX IT CANNOT RUN BEFORE IT BUILDS, AND PRINTS THE
## REASON A BLOCKING EDGE FAILED.
##
## Two defects seen together on CI container runners, where `nix` on PATH is
## a wrapper script that starts the host's client from the store:
##
## * A pure locked flake's `nix-eval` edge was planned with the script as its
##   Nix. The engine accepts that edge only when its Nix is a `/nix/store`
##   path (Edge-Derived-Identities.md §5.3), so it refused the edge when it
##   graded the run, after the rest of the graph had been built. The
##   activation now refuses at planning, naming the script and the remedy.
## * The provider compile then ended `asBlocked (blocked by <edge>)`, and
##   that line was all `repro exec` printed; the edge's own report stayed in
##   `.repro/dev-env/*/provider-compile-failure.log`, which CI does not keep.
##   The report now carries the blocking edge's own reason.
##
## What is asserted, through the real `repro exec -- true`:
##   * a `nix` first on PATH that is a script, and a recipe whose Nix tool is
##     a pure locked flake (on a host that can isolate its evaluation; one
##     that cannot re-evaluates it, and the case is skipped, saying so): the
##     command fails, its output names the script,
##     says it is a script and not below `/nix/store`, and names
##     `REPRO_FOREIGN_ENV_NIX`; the script never starts the edge's evaluation
##     or its fetch, no engine action launched (no per-action log), and no
##     provider was compiled;
##   * a recipe whose Nix tool is re-evaluated (no flake), with a Nix whose
##     realisation (the `nix-realise` process edge) fails with a reason of
##     its own: the command fails, the provider compile is reported blocked,
##     and the edge's reason is in the command's output. Its controls: the
##     script recorded the evaluation and the realisation, and per-action
##     logs exist, so the first case's empty record and empty list are not
##     vacuous.
##
## MOCK POLICY. The engine, the recipe compile and the edges are real; the
## recipe is compiled with the dev shell's compilers, named by the caller
## (`REPRO_NIM_COMPILER`, `REPRO_BOOTSTRAP_CC`, both `/nix/store` paths), so
## that no compiler is asked of Nix. The Nix is a script in front of the
## host's own client: in the first case it is the layout under test, in the
## second it answers the evaluation with a derivation path nobody has, fails
## the realisation (`nix build`) with a known reason, and runs the real
## client for the store queries. Nothing is realised and nothing is
## written to the host's store by either case.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_core/nix_eval
import repro_core/process_env
import repro_core/process_streams
import repro_test_support/reasoned_skip

const
  LinuxOnlyReason = "[platform N/A] the container layout measured is Linux"
  NoStoreNixReason = "[host N/A] the host's nix does not resolve to a " &
    "/nix/store path, so there is no real client to wrap"
  NoCompilersReason = "[setup N/A] REPRO_NIM_COMPILER and REPRO_BOOTSTRAP_CC " &
    "must both name a /nix/store program (the dev shell's nim and gcc " &
    "wrapper); without them the recipe compile asks Nix for its compilers"

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

const Recipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package devEnvProbe:
  uses:
    "sh"
    "probeTool"
  devEnv:
    setEnv "DEV_ENV_PROBE", "ready"

package probeTool:
  provisioning:
    nixPackage "probeTool", executablePath = "bin/probe-tool",
      expressionFile = "tool/default.nix",
      lockIdentity = "nix-eval-edge-it-cannot-run"
"""

proc storeProgram(path: string): bool =
  path.startsWith("/nix/store/") and fileExists(path)

proc compilersNamed(): bool =
  storeProgram(getEnv("REPRO_NIM_COMPILER")) and
    storeProgram(getEnv("REPRO_BOOTSTRAP_CC"))

proc realNix(): string =
  let found = findExe("nix")
  if found.len == 0: return ""
  try: expandFilename(found) except OSError: ""

proc project(root: string; flake: bool): string =
  result = root / "project"
  createDir(result / "tool")
  writeFile(result / "repro.nim", Recipe)
  writeFile(result / "tool" / "default.nix", "{ }\n")
  if flake:
    writeFile(result / "tool" / "flake.nix", "{ outputs = { self }: { }; }\n")
    writeFile(result / "tool" / "flake.lock",
      "{ \"nodes\": { \"root\": { } }, \"root\": \"root\", \"version\": 7 }\n")

proc writeScript(path, body: string) =
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc exec(project, store: string; pathFront = "";
          foreignNix = ""): tuple[output: string; exitCode: int] =
  var env = inheritedEnvTable()
  env["REPRO_STORE_ROOT"] = store
  env["REPRO_TOOL_PROVISIONING"] = "path"
  env["REPRO_TOOL_PROVISIONING_OVERRIDES"] = "probeTool=nix"
  env["REPRO_DAEMON"] = "off"
  env["REPROBUILD_NO_RUNQUOTA"] = "1"
  if env.hasKey("REPRO_FOREIGN_ENV_NIX"):
    env.del("REPRO_FOREIGN_ENV_NIX")
  if foreignNix.len > 0:
    env["REPRO_FOREIGN_ENV_NIX"] = foreignNix
  if pathFront.len > 0:
    env["PATH"] = pathFront & ":" & getEnv("PATH")
  let p = startProcess(reproBin, workingDir = project,
    args = ["exec", "--", "true"], env = env, options = {poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc actionLogs(root: string): seq[string] =
  if dirExists(root):
    for path in walkDirRec(root, yieldFilter = {pcFile}):
      if path.endsWith(".stdout.log") or path.endsWith(".stderr.log"):
        result.add(path)

proc providerArtifacts(root: string): seq[string] =
  if dirExists(root):
    for path in walkDirRec(root, yieldFilter = {pcFile}):
      if path.endsWith("provider-compile.rbsz"):
        result.add(path)

suite "repro exec and a nix-eval edge it cannot run":

  test "a nix on PATH that is a script is refused before anything is built":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      let nix = realNix()
      if not storeProgram(nix):
        skip(NoStoreNixReason)
      elif not compilersNamed():
        skip(NoCompilersReason)
      else:
        let root = createTempDir("repro-t-exec-nix-script-", "")
        defer: removeDir(root)
        let dir = project(root, flake = true)
        let bin = root / "bin"
        createDir(bin)
        let script = bin / "nix"
        let log = root / "nix-starts"
        writeScript(script, "echo \"$*\" >> " & quoteShell(log) & "\n" &
          "export NIX_REMOTE=daemon\n" &
          "exec " & quoteShell(nix) & " \"$@\"\n")
        # The same probe planning runs (§5.3): a host that cannot isolate a
        # pure evaluation (no user namespaces, IPv6 off) re-evaluates every
        # flake, by any Nix, and has nothing to refuse.
        if hostNixEvalIsolator(script).executable.len == 0:
          skip("[host N/A] this host cannot isolate a pure evaluation, so " &
            "the flake is re-evaluated (Edge-Derived-Identities.md §5.3) " &
            "and a script is no reason to refuse it")
        else:
          let ran = exec(dir, root / "store", pathFront = bin)
          checkpoint ran.output
          check ran.exitCode != 0
          check script in ran.output
          check "is a script" in ran.output
          check "not below /nix/store" in ran.output
          check "REPRO_FOREIGN_ENV_NIX" in ran.output
          let starts = if fileExists(log): readFile(log) else: ""
          checkpoint "script starts:\n" & starts
          check "--write-to" notin starts
          check "flake archive" notin starts
          let logs = actionLogs(dir / ".repro")
          checkpoint "action logs: " & $logs
          check logs.len == 0
          check providerArtifacts(dir / ".repro").len == 0

  test "a blocked provider compile prints the blocking edge's own reason":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      let nix = realNix()
      if not storeProgram(nix):
        skip(NoStoreNixReason)
      elif not compilersNamed():
        skip(NoCompilersReason)
      else:
        let root = createTempDir("repro-t-exec-nix-blocked-", "")
        defer: removeDir(root)
        let dir = project(root, flake = false)
        let marker = "edge-own-reason-" & $getCurrentProcessId()
        let log = root / "nix-starts"
        let script = root / "nix"
        # The evaluation "succeeds" with a derivation path nobody has, and the
        # realisation, a process edge (`nix-realise`), fails with the reason
        # under test. Neither touches the store; everything else (the
        # store's settings, which the planner reads) goes to the real client.
        writeScript(script, "echo \"$*\" >> " & quoteShell(log) & "\n" &
          "case \" $* \" in\n" &
          "  *\" --write-to \"*) prev=; for a in \"$@\"; do " &
          "[ \"$prev\" = --write-to ] && printf %s " &
          quoteShell("/nix/store/" & repeat('0', 32) & "-fake.drv") &
          " > \"$a\"; prev=$a; done; exit 0 ;;\n" &
          "  *\" build \"*) echo " & quoteShell(marker) & " >&2; exit 3 ;;\n" &
          "esac\n" &
          "exec " & quoteShell(nix) & " \"$@\"\n")
        let ran = exec(dir, root / "store", foreignNix = script)
        checkpoint ran.output
        check ran.exitCode != 0
        check "__repro_provider_compile asBlocked" in ran.output
        check marker in ran.output
        # The control for the first case: this record shows an edge's
        # evaluation when one starts, and the realisation that failed.
        let starts = if fileExists(log): readFile(log) else: ""
        checkpoint "script starts:\n" & starts
        check "--write-to" in starts
        check " build " in starts
        # And per-action logs exist when an action launched, so the first
        # case's empty list is not vacuous.
        check actionLogs(dir / ".repro").len > 0
