## Resolving a source path never starts `nix`.
##
## WHY. When a package's `*_SRC` variable was unset and no sibling checkout
## answered, three resolvers ran `nix eval` on this checkout's own flake to read
## the variable from its dev shell: `config.nims`, which EVERY Nim compile here
## reads, the recipe's `sourceOnlyPackagePath`, and `scripts/source_paths.sh`.
## Evaluating a changed checkout copies all of it into the Nix store, hundreds of
## megabytes each time, so a few compiles outside the dev shell could fill a
## disk. Nothing said so: the calls' errors were discarded.
##
## HOW. A stand-in `nix` stands first on `PATH`. It writes one line per call and
## then ANSWERS, with a tree that carries every marker, so a resolver that asks
## gets a usable path and shows nothing else. Each resolver runs in a scratch
## tree with a `flake.nix`, no siblings and every variable cleared. The real
## `config.nims` runs under the real compiler, and the real shell functions
## under a real `bash`.
##
## WHAT STANDS IN: only `nix`. The real one would do what this test forbids.
##
## POSIX only: the stand-in is a shell script, and on Windows there is no Nix.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_core/process_env
import repro_dsl_stdlib/source_only_packages

const
  Packages = {
    "BEARSSL_SRC": "bearssl/abi/consttypes.nim",
    "SHM_GSET_SRC": "shm_gset.nim",
    "CLI_SPEC_SRC": "clispec.nim",
    "ENTRYPOINTS_SRC": "entrypoints.nim",
    "EXEC_PROTOCOLS_SRC": "exec_protocols.nim",
    "CONFUTILS_SRC": "confutils.nim",
  }
    ## Each variable `config.nims` used to ask Nix for, with its marker.
  ShellResolvers = {
    "BEARSSL_SRC": "resolve_bearssl_src",
    "CLI_SPEC_SRC": "resolve_cli_spec_src",
    "ENTRYPOINTS_SRC": "resolve_entrypoints_src",
    "EXEC_PROTOCOLS_SRC": "resolve_exec_protocols_src",
    "CONFUTILS_SRC": "resolve_confutils_src",
  }
  Root = currentSourcePath().parentDir.parentDir.parentDir

type Scratch = object
  top, tree, answer, log: string
    ## `tree` is the checkout the resolvers see; `answer` is what the stand-in
    ## says the variable holds.

proc newScratch(): Scratch =
  result.top = createTempDir("repro-no-nix-", "")
  result.tree = result.top / "work" / "reprobuild"
  result.answer = result.top / "answer"
  result.log = result.top / "nix-calls"
  createDir(result.tree)
  writeFile(result.tree / "flake.nix", "{ outputs = _: { }; }\n")
  for (_, marker) in Packages:
    createDir(parentDir(result.answer / marker))
    writeFile(result.answer / marker, "")
  let nix = result.top / "bin" / "nix"
  createDir(parentDir(nix))
  writeFile(nix, "#!/bin/sh\n" &
    "printf '%s\\n' \"$*\" >> " & quoteShell(result.log) & "\n" &
    "case \"$*\" in\n" &
    "  *currentSystem*) printf x86_64-linux ;;\n" &
    "  *) printf '%s' " & quoteShell(result.answer) & " ;;\n" &
    "esac\n")
  setFilePermissions(nix, {fpUserRead, fpUserWrite, fpUserExec})

proc nixCalls(s: Scratch): seq[string] =
  if fileExists(s.log): readFile(s.log).strip().splitLines() else: @[]

proc addConfig(s: Scratch) =
  ## The real `config.nims`, and the one module it imports.
  let policy = "libs/repro_core/src/repro_core/sibling_source_policy.nim"
  createDir(parentDir(s.tree / policy))
  copyFile(Root / "config.nims", s.tree / "config.nims")
  copyFile(Root / policy, s.tree / policy)
  writeFile(s.tree / "probe.nim", "discard\n")

proc run(s: Scratch; args: openArray[string];
         extra: openArray[(string, string)] = []):
    tuple[output: string, exitCode: int] =
  ## `args` in the scratch tree, with the stand-in first on `PATH` and every
  ## package variable cleared.
  var env = inheritedEnvTable()
  for (name, _) in Packages:
    env[name] = ""
  env.prependPathEntry(s.top / "bin")
  for (name, value) in extra:
    env[name] = value
  execCmdEx(quoteShellCommand(args), env = env, workingDir = s.tree)

proc lineNaming(output, name: string): string =
  ## The line that says how to get `name`. Never the whole output, which could
  ## hold the expected words in another package's line.
  for line in output.splitLines():
    if name in line and "nix develop" in line:
      return line
  "no line names " & name & " and the dev shell"

suite "a source path is never asked of nix":

  when not defined(windows):

    test "the stand-in nix is found, answers and is counted":
      let s = newScratch()
      defer: removeDir(s.top)
      check s.run(["nix", "eval", "x"]).output.strip() == s.answer
      check s.nixCalls == @["eval x"]

    test "config.nims asks nix nothing and says how to get each variable":
      let s = newScratch()
      defer: removeDir(s.top)
      s.addConfig()
      let dump = s.run(["nim", "dump", "--dump.format:json", "./probe.nim"])
      check s.nixCalls == newSeq[string]()
      check dump.exitCode == 0
      checkpoint(dump.output)
      for (name, _) in Packages:
        check "  fix: build from inside" in lineNaming(dump.output, name)
      # The control: set, each variable's tree is taken and nothing is said.
      var given: seq[(string, string)]
      for (name, _) in Packages:
        given.add((name, s.answer))
      let told = s.run(["nim", "dump", "--dump.format:json", "./probe.nim"], given)
      check s.answer in told.output
      for (name, _) in Packages:
        check ("added no --path for " & name) notin told.output

    test "two compiles outside the dev shell ask nix nothing and both succeed":
      # A compile that needs none of the packages must not be stopped either:
      # `config.nims` cannot know which ones it needs.
      let s = newScratch()
      defer: removeDir(s.top)
      s.addConfig()
      for round in 1 .. 2:
        let compile = s.run(["nim", "c", "--compileOnly", "--hints:off",
          "--nimcache:" & s.top / "cache", "probe.nim"])
        checkpoint(compile.output)
        check s.nixCalls == newSeq[string]()
        check compile.exitCode == 0

    test "the recipe's resolver asks nix nothing and names the dev shell":
      let s = newScratch()
      defer: removeDir(s.top)
      const Name = "REPRO_TEST_UNSET_SRC"
        # Not a real package's: the dev shell may export those.
      let (before, path) = (getCurrentDir(), getEnv("PATH"))
      setCurrentDir(s.tree)
      putEnv("PATH", s.top / "bin" & PathSep & path)
      var said = ""
      try:
        said = "resolved to " & sourceOnlyPackagePath(Name, ["../absent"],
          BearsslModuleMarker).path
      except OSError as err:
        said = err.msg
      finally:
        putEnv("PATH", path)
        setCurrentDir(before)
      check s.nixCalls == newSeq[string]()
      check ("$" & Name & " (unset); ../absent.") in said
      check "enter this repository's dev shell (`nix develop`" in said

    test "the build scripts' resolvers ask nix nothing and name the dev shell":
      let s = newScratch()
      defer: removeDir(s.top)
      let script = Root / "scripts" / "source_paths.sh"
      for (name, resolver) in ShellResolvers:
        let r = s.run(["bash", "-c", "source \"$1\"; \"$2\"", "bash", script,
          resolver])
        checkpoint(name & ": " & r.output)
        check s.nixCalls == newSeq[string]()
        check r.exitCode == 2
        check "nix develop" in r.output
        check name in r.output
