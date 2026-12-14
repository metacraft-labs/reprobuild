## M19 deliverable 5, part 5c-ii, `t_dev_env_resolves_each_nix_tool_once`
## (Edge-Derived-Identities.md §5.4, the amendment "5c, the plan", items 4
## and 5).
##
## A development-environment activation (`repro exec`, `shell`, `run`,
## `tasks`) first makes sure of the compilers that compile the recipe
## (`ensureBootstrapToolchainEnv`). Each was realised by a private
## provisioning run of its own, configured apart from the command. Item 5
## makes them a bootstrap graph of their own, through the runner of the
## tools' bootstrap graph (`ensureBootstrapToolchain`).
##
## The activation also runs each Nix tool's `nix-eval` and `nix-realise`
## edges as nodes of its own graph, into its own tool store. It then
## resolved every tool a second time, for its tool identity: into the user
## store, through a private provisioning run per tool, with a receipt of its
## own; and a warm activation realised the tool once more for the identity
## cache's key. Item 4 (decided by the operator, 2026-12-04: the
## activation-private store) resolves each Nix tool against the
## activation's store, reading the receipt its own graph wrote at the
## standard path there.
##
## What this test asserts, through the real `repro exec`, cold and warm:
##   * the compilers are realised, into the user store's receipts;
##   * a Nix tool has one receipt, at the standard path in the activation's
##     store, none in the user store and none namespaced, and the command
##     runs the executable that receipt names (item 4);
##   * the warm activation realises nothing again: the receipt is the cold
##     one, unrewritten;
##   * no private provisioning run starts: no record in any
##     `provisioning/cache`, under the project's `.repro` or the user store;
##   * a selector tool, whose evaluation edge is not cacheable, is evaluated
##     once per activation, not once per graph the activation runs.
##
## MOCK POLICY -- NO MOCKS. The real graph-built `repro` activates a real
## recipe and realises the compilers by their routes on this host, with the
## host's Nix. The Nix tool is a real expression, evaluated and realised by
## the host's Nix. Every other tool comes from PATH
## (`REPRO_TOOL_PROVISIONING=path`, with a per-tool override naming the Nix
## one), and the user store is the test's own (`REPRO_STORE_ROOT`).

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, streams, strtabs, strutils, tempfiles, times, unittest]

import repro_core/nix_receipt
import repro_core/process_streams
import repro_test_support/reasoned_skip

const
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the tool is realised by Nix"

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

const PathOnlyRecipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package devEnvProbe:
  uses:
    "sh"
  devEnv:
    setEnv "DEV_ENV_PROBE", "ready"
"""

const Recipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package devEnvProbe:
  uses:
    "sh"
    "realTool"
  devEnv:
    setEnv "DEV_ENV_PROBE", "ready"

package realTool:
  provisioning:
    nixPackage "realTool", executablePath = "bin/real-tool",
      expressionFile = "ci/real-tool.nix",
      lockIdentity = "dev-env-probe-real-tool"
"""

const SelectorRecipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package devEnvProbe:
  uses:
    "sh"
    "selectorTool"
  devEnv:
    setEnv "DEV_ENV_PROBE", "ready"

package selectorTool:
  provisioning:
    nixPackage ".#hello-sh", executablePath = "bin/reprobuild-nix-daemon-fixture"
"""

proc expressionText(marker: string): string =
  ## A tool that prints the marker and the path it was run from.
  "let pkgs = import " & repoRoot() / StdlibNixRel / "nixpkgs.nix" &
    "; in pkgs.runCommand \"repro-t-dev-env-once-" & marker & "\" { } ''\n" &
    "  mkdir -p $out/bin\n" &
    "  printf '#!/bin/sh\\necho " & marker & " \"$0\"\\n' > $out/bin/real-tool\n" &
    "  chmod +x $out/bin/real-tool\n''\n"

proc exec(project, store, command: string; overrides = "";
    nixWrapper = ""): tuple[output: string; exitCode: int] =
  ## One `repro exec -- <command>`, as a developer runs it, with this test's
  ## user store and `overrides` as the per-tool overrides.
  var env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  env["REPRO_STORE_ROOT"] = store
  env["REPRO_TOOL_PROVISIONING"] = "path"
  env["REPRO_DAEMON"] = "off"
  if overrides.len > 0:
    env["REPRO_TOOL_PROVISIONING_OVERRIDES"] = overrides
  if nixWrapper.len > 0:
    env["REPRO_FOREIGN_ENV_NIX"] = nixWrapper
  # The compilers that compile the recipe are realised by their own routes,
  # not named by the caller (a development shell names them).
  for name in ["REPRO_NIM_COMPILER", "REPRO_BOOTSTRAP_CC"]:
    if env.hasKey(name):
      env.del(name)
  let p = startProcess(reproBin, workingDir = project,
    args = ["exec", "--", command], env = env,
    options = {poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc filesUnder(root, marker: string): seq[string] =
  if dirExists(root):
    for path in walkDirRec(root, yieldFilter = {pcFile}):
      if marker in path:
        result.add(path)

suite "a dev-env activation realises its toolchain in graphs":
  test "the compilers that compile the recipe are one bootstrap graph":
    # Item 5, alone: a recipe with no Nix tool, so whatever is realised is
    # the bootstrap toolchain. On this host its routes are Nix ones.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let root = createTempDir("repro-t-dev-env-compilers-", "")
        defer: removeDir(root)
        let project = root / "project"
        let store = root / "store"
        createDir(project)
        writeFile(project / "repro.nim", PathOnlyRecipe)
        for round in ["cold", "warm"]:
          checkpoint round
          let ran = exec(project, store, "true")
          checkpoint ran.output
          require ran.exitCode == 0
          # The compilers were realised, into the user store's receipts ...
          check filesUnder(store, "/provisioning/receipts/").len > 0
          # ... by the compilers' graph, not by a private run per compiler.
          check filesUnder(store, "/provisioning/cache/").len == 0
          check filesUnder(project / ".repro", "/provisioning/cache/").len == 0

  test "a Nix tool is realised once, into the activation's store, and " &
      "the command runs that realisation":
    # Item 4: the activation's graph realises the tool at the standard
    # receipt path of the activation's own store, and its resolution reads
    # that receipt.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let root = createTempDir("repro-t-dev-env-once-", "")
        defer: removeDir(root)
        let project = root / "project"
        let store = root / "store"
        createDir(project / "ci")
        writeFile(project / "repro.nim", Recipe)
        let marker = "once-" & $getCurrentProcessId()
        writeFile(project / "ci" / "real-tool.nix", expressionText(marker))
        var coldReceipt = ""
        var coldWritten: Time
        for round in ["cold", "warm"]:
          checkpoint round
          let ran = exec(project, store, "real-tool", overrides = "realTool=nix")
          checkpoint ran.output
          require ran.exitCode == 0
          let line = ran.output.strip().splitLines()[^1]
          check line.startsWith(marker & " ")
          # One receipt, at the standard path of the activation's store ...
          var receipts: seq[string]
          for path in filesUnder(project / ".repro",
              "/tool-store/provisioning/receipts/nix-tool-provision.realTool."):
            if path.endsWith(".receipt"):
              receipts.add(path)
          checkpoint $receipts
          check receipts.len == 1
          # ... none namespaced, and none in the user store.
          check filesUnder(project / ".repro", "/nix-provision/").len == 0
          check filesUnder(store,
            "/provisioning/receipts/nix-tool-provision.realTool.").len == 0
          if receipts.len == 1:
            # The command ran the executable that receipt names.
            let entries = parseNixReceipt(readFile(receipts[0]))
            require entries.len >= 1
            check line == marker & " " & entries[0].storePath /
              "bin" / "real-tool"
            if round == "cold":
              coldReceipt = receipts[0]
              coldWritten = getLastModificationTime(receipts[0])
            else:
              # The warm activation realised nothing again: the cold
              # receipt, unrewritten (a realisation writes a new file and
              # renames it into place).
              check receipts[0] == coldReceipt
              check getLastModificationTime(receipts[0]) == coldWritten
          # No private provisioning run, for the tool or the compilers.
          check filesUnder(project / ".repro", "/provisioning/cache/").len == 0
          check filesUnder(store, "/provisioning/cache/").len == 0

  test "an activation evaluates a selector tool once":
    # A local-flake selector's evaluation edge is not cacheable
    # (Edge-Derived-Identities.md §5.3 item 2), so every activation evaluates
    # it, and once is enough: the provisioning actions that ran beside the
    # provider (its compile, or on their own beside a fresh one) are not run
    # again in the introspection's graph. A selector is what codetracer's
    # tools are; measured 2026-12-13 there, a no-op `repro exec` walked its
    # 126 provisioning actions twice and spent about 9.5 minutes re-running
    # 61 evaluations. Because the edge is uncacheable either way, the
    # counting wrapper below cannot change whether it re-runs.
    # Both rounds take the provider-compile branch (warm, the compile is
    # served from the cache); the fresh-provider branch is not reached on a
    # host whose compiler is not a static ELF.
    # Negative control, 2026-12-13: the pinned unfixed engine (0.2.38) ran
    # the same selector action twice per activation, cold and warm, once in
    # each of the activation's two engine runs.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      let realNix = findExe("nix")
      if realNix.len == 0:
        skip(NoNixReason)
      else:
        let root = createTempDir("repro-t-dev-env-selector-once-", "")
        defer: removeDir(root)
        let project = root / "project"
        let store = root / "store"
        createDir(project)
        # A local flake whose `hello-sh` names a locked nixpkgs.
        for name in ["flake.nix", "flake.lock"]:
          copyFile(repoRoot() / "tests/fixtures/nix-daemon-local-flake" / name,
            project / name)
        writeFile(project / "repro.nim", SelectorRecipe)
        # The flake's locked nixpkgs, fetched before the counted rounds with
        # the real Nix: a fetch during the cold round would be a monitor
        # loss, which rightly sends the evaluation round again.
        let prefetch = execCmdEx(quoteShell(realNix) &
          " --extra-experimental-features 'nix-command flakes' flake archive",
          workingDir = project)
        checkpoint prefetch.output
        require prefetch.exitCode == 0
        # A wrapper around the host's Nix that writes one line for each
        # `nix eval` naming the selector, then runs the real Nix.
        let log = root / "selector-evaluations.log"
        let wrapper = root / "nix"
        writeFile(wrapper, "#!/bin/sh\n" &
          "case \" $* \" in *\" eval \"*'#hello-sh'*) echo x >> " &
          quoteShell(log) & " ;; esac\n" &
          "exec " & quoteShell(realNix) & " \"$@\"\n")
        setFilePermissions(wrapper, {fpUserRead, fpUserWrite, fpUserExec})
        for round in ["cold", "warm"]:
          checkpoint round
          if fileExists(log):
            removeFile(log)
          let ran = exec(project, store, "reprobuild-nix-daemon-fixture",
            overrides = "selectorTool=nix", nixWrapper = wrapper)
          checkpoint ran.output
          require ran.exitCode == 0
          check ran.output.strip().splitLines()[^1] ==
            "reprobuild-nix-daemon-fixture"
          let evaluations =
            if fileExists(log): readFile(log).count('x') else: 0
          checkpoint round & ": " & $evaluations & " evaluations"
          check evaluations == 1
