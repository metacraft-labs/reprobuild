## Compiling a disk DSL source for ``repro disk``: the ``DiskoSourceRunner``
## that ``disko_source.loadDiskoFromSource`` is handed for a
## ``hardware "<id>":`` Nim file.
##
## Its own module because it takes its configuration from
## ``repro_profile_compile``, which the ReproOS Anywhere storage broker does
## not compile (``disko_source`` says why that matters). The broker loads
## pre-computed ``.json`` layouts and never imports this.

import std/[os, strutils]
when defined(posix):
  from std/posix import mkdtemp
else:
  import std/tempfiles

from repro_core/nim_configuration_trust import
  requireTrustedRecipeConfiguration
from repro_profile_compile/compile import ProfileCompileDefines,
  finishProfileNim, profileCompileEnvAdditions, requireReprobuildSources,
  resolveProfileNimCompiler, stageProfileFiles, startProfileNim,
  unstageProfileFiles
from repro_profile_compile/sources import profileNimPaths

import ./disko_source

const DiskoMainModuleName* = "repro_disk_source.nim"
  ## The one-line main module `runDiskoSource` writes in its private
  ## directory. Not `hardware.nim`: the module name must not be one the
  ## included file could import.

proc privateCompileDir(): string =
  ## A fresh directory under the temporary directory, created mode 0700 in
  ## one step by `mkdtemp(3)` whatever the umask, so no other account can
  ## add a file to it or replace one between our write and Nim's read.
  ## Windows has no mode to set: the per-user temporary directory's ACL is
  ## what bounds who can write there.
  when defined(posix):
    var tmpl = getTempDir() / "repro-disk-XXXXXX"
    if mkdtemp(tmpl.cstring) == nil:
      raiseOSError(osLastError(),
        "cannot create a private directory from " & tmpl)
    tmpl
  else:
    createTempDir("repro-disk-", "")

proc runDiskoSource*(diskoNim: string): tuple[output: string; exitCode: int] =
  ## Run the disk DSL file `diskoNim` with `nim r` and return its combined
  ## output and exit code. Raises `CompileFailure` when there is no compiler
  ## or no reprobuild sources to compile against,
  ## `RecipeConfigurationRefusedError` when a configuration file the compile
  ## would evaluate is not trustworthy, and `OSError` when its private
  ## directory cannot be made.
  ##
  ## THE PATH SET IS THE PROFILE COMPILE'S. A `hardware.nim` imports the
  ## same DSL a profile does, and that DSL reaches packages outside
  ## `libs/*/src` (nimcrypto, the serialization packages, clispec, ...).
  ## reprobuild's `config.nims` resolves those, and Nim reads it only for a
  ## main module inside the tree, so a host's `/etc/repro/hardware.nim`
  ## never saw it. The loader used to pass a list of its own (the current
  ## directory, the source root, `libs/*/src`) and failed outside the tree
  ## with `cannot open file: nimcrypto/sha2`. Every piece now comes from the
  ## profile compile (`repro_profile_compile/compile`): the source-root
  ## check, the compiler, `profileNimPaths`, `ProfileCompileDefines`
  ## (`reproEvalMode`, so the `hardware` macro evaluates when the program
  ## runs instead of compiling the thin mode), the `*_SRC` environment
  ## additions, and the staged `config.nims` that includes reprobuild's.
  ##
  ## A MAIN MODULE IN A PRIVATE DIRECTORY, AND NO CONFIGURATION ABOVE IT.
  ## The profile compile stages its `config.nims` wrapper beside the
  ## profile. A disk file's default home is `/etc/repro`, which a planner
  ## run by an ordinary user cannot write and should not touch, so the
  ## wrapper is staged beside a one-line main module that `include`s the
  ## file, in a directory only this user can write (`privateCompileDir`).
  ## That directory lies under the temporary directory, whose ancestors
  ## (`/tmp` itself) other accounts can write, so Nim is told not to read
  ## any configuration above it (`--skipParentCfg`): the configuration the
  ## compile evaluates is the staged wrapper and what it includes. The
  ## trust check every profile compile applies
  ## (`requireTrustedRecipeConfiguration`) still runs before Nim starts.
  ## The file's own imports resolve against its own directory (Nim looks an
  ## import up from the file that holds it), and the plan no longer depends
  ## on the directory the command runs in.
  let repoRoot = absolutePath(diskoCompilerRoot())
  requireReprobuildSources(repoRoot)
  let nimExe = resolveProfileNimCompiler()
  let scratch = privateCompileDir()
  defer: removeDir(scratch)
  let nimcache = scratch / "nimcache"
  createDir(nimcache)
  let mainModule = scratch / DiskoMainModuleName
  writeFile(mainModule, "include " &
    escape(absolutePath(diskoNim).replace('\\', '/')) & "\n")
  let staged = stageProfileFiles(mainModule, repoRoot)
  try:
    requireTrustedRecipeConfiguration(mainModule, compiled = "disk layout")
    var argv = @[nimExe, "r", "--skipParentCfg", "--hints:off",
      "--warnings:off", "--verbosity:0", "--nimcache:" & nimcache]
    for define in ProfileCompileDefines:
      argv.add "-d:" & define
    for path in profileNimPaths(repoRoot):
      argv.add "--path:" & path
    argv.add mainModule
    result = finishProfileNim(startProfileNim(argv, scratch,
      profileCompileEnvAdditions(repoRoot)))
  finally:
    unstageProfileFiles(staged)
