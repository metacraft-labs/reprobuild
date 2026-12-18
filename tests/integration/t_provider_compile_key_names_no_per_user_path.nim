## The recipe-relative provider compile's portable key names no per-user
## path: two users who build the same recipe, each from their own checkout
## location, with their own home directory and their own action cache,
## compute the same weak fingerprint for it.
##
## MOCK POLICY — NO MOCKS ARE USED IN THIS FILE, AND NONE MAY BE ADDED.
## The test drives the real ``build/bin/repro`` binary as a subprocess
## against a real recipe in real temporary directories, with a real Nim
## compile of a real provider binary under the real monitor. What it
## checks is which absolute paths reach the edge's portable fingerprint,
## and only the production planner, launch, monitor and portable
## classifier decide that.
##
## Why the key could carry them. A closed launch no longer passes the
## caller's ``HOME`` (it pins a synthetic one), but the provider compile
## named paths of its own: the compiler's cache directory sat under the
## operator's home, its identity directory under the action-cache root,
## and the relocation anchors the compile's command line is rewritten
## against included the home directory. Each of those put the user's home
## or action-cache location into the compile's argv or its observed
## inputs, so two users never agreed on a fingerprint and the compile was
## never served across them.
##
## The property. A producer builds at ``<tmp>/a/proj`` with home
## ``<tmp>/home-a``, action cache ``<tmp>/ac-a`` and store root
## ``<tmp>/st-a``; a consumer builds a byte-identical copy at
## ``<tmp>/b/deeper/still/proj`` with home ``<tmp>/home-b/x``, action cache
## ``<tmp>/elsewhere/ac-b`` and store root ``<tmp>/b-store/root``. Every path
## differs, and each differs in depth too, so a key that merely strips a
## prefix of the right length cannot pass. The recipe-relative edge's
## ``portable-miss: weak=`` digest must be equal on both sides.
##
## The store roots are chosen so the two roots compare the other way on
## each side: the producer's action cache sorts before its store root, the
## consumer's after. The compile's relocation anchors were sorted by
## physical path, so the two roots swapped places in its argv, and in the
## identity directory named from it, on two such hosts.
##
## The provider binary the producer's compile wrote must not contain the
## producer's checkout path, nor the reprobuild checkout it was built
## against: a binary that embeds either cannot be served to another
## checkout (Caching-Architecture D4).
##
## Positive control: editing the recipe on a third copy DOES change the
## weak digest, so equality is not a probe that cannot see the key move.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off, so nothing is published or
# looked up remotely. The weak digest is computed regardless.
import repro_test_support/binary_cache_route
import repro_test_support/reasoned_skip
from repro_core/process_streams import drainStream
import std/[os, osproc, streams, strtabs, strutils, unittest]
import repro_core/process_env
import repro_interface_artifacts

const RecipeSource = """
import repro_project_dsl

package userpathprobe:
  build:
    discard
"""

const EdgePrefix = "providerCompileEdge: recipe-relative "
const WeakPrefix = "portable-miss: weak="

proc reproBinary(repoRoot: string): string =
  repoRoot / "build" / "bin" / addFileExt("repro", ExeExt)

proc recipeRelativeWeak(output: string): string =
  ## The weak digest the recipe-relative edge reported, or "". The
  ## `portable-*` lines follow their `providerCompileEdge:` line; a
  ## location-bound edge's lines that follow are not this edge's.
  var inEdge = false
  for line in output.splitLines:
    let stripped = line.strip()
    if stripped.startsWith("providerCompileEdge: "):
      inEdge = stripped.startsWith(EdgePrefix)
    elif inEdge and stripped.startsWith(WeakPrefix):
      return stripped[WeakPrefix.len .. ^1]
  ""

proc buildAs(reproBin, projectRoot, home, actionCacheRoot, storeRoot: string):
    tuple[output: string; exitCode: int] =
  createDir(home)
  createDir(actionCacheRoot)
  createDir(storeRoot)
  let env = inheritedEnvTable()
  env["HOME"] = home
  env["REPRO_PORTABLE_CACHE"] = "1"
  env["REPRO_STORE_ROOT"] = storeRoot
  let p = startProcess(reproBin,
    args = ["build", "--daemon=off", "--tool-provisioning=path",
      "--action-cache-root=" & actionCacheRoot, "--progress=quiet",
      "--measure=trace", "--log=actions", projectRoot],
    workingDir = projectRoot, env = env, options = {poStdErrToStdOut})
  defer: p.close()
  let output = drainStream(p.outputStream)
  (output: output, exitCode: p.waitForExit())

proc project(dir, source: string): string =
  createDir(dir)
  writeFile(dir / "repro.nim", source)
  dir

suite "the provider compile's portable key names no per-user path":

  test "two users at different locations compute the same weak key":
    when defined(windows):
      # The pinned home and the action-cache root are logical on Windows
      # too, but the provider compile's portable roots there are not yet
      # measured; this case is Linux and macOS evidence.
      skip("the provider compile's portable roots are measured on POSIX only")
    else:
      let repoRoot = getCurrentDir()
      let reproBin = reproBinary(repoRoot)
      if not fileExists(reproBin):
        checkpoint("missing " & reproBin & "; run `just build` first")
        fail()
      else:
        let tempRoot = getTempDir() / ("rb-upk-" & $getCurrentProcessId())
        removeDir(tempRoot)
        createDir(tempRoot)
        defer: removeDir(tempRoot)

        let producer = buildAs(reproBin,
          project(tempRoot / "a" / "proj", RecipeSource),
          tempRoot / "home-a", tempRoot / "ac-a", tempRoot / "st-a")
        let producerWeak = recipeRelativeWeak(producer.output)
        checkpoint("producer weak=" & producerWeak)
        if producer.exitCode != 0 or producerWeak.len == 0:
          checkpoint(producer.output)
        require producer.exitCode == 0
        require producerWeak.len > 0

        # The compiled provider names no checkout either: with full stack
        # trace paths it held the recipe's absolute path as line
        # information, so the edge's output embedded the checkout and its
        # record could not cross checkouts (Caching-Architecture D4).
        var producerBinary = ""
        for path in walkDirRec(tempRoot / "ac-a"):
          if path.extractFilename == "project-provider":
            producerBinary = path
            break
        checkpoint("producer binary: " & producerBinary)
        require producerBinary.len > 0
        let binaryBytes = readFile(producerBinary)
        check (tempRoot / "a" / "proj") notin binaryBytes
        # Nor the reprobuild checkout the compile builds against: its C
        # sources' `__FILE__` held it until the compile mapped it away
        # (`-ffile-prefix-map`).
        check (repoRoot & "/") notin binaryBytes
        # The edge's artifact, beside the binary's directory, is shared with
        # it, so it names no path of this host either: the binary relative
        # to the edge's directory, and no compiler command, sources or
        # console output (each named the recipe, the action cache and the
        # library checkouts).
        let artifactPath = producerBinary.parentDir.parentDir /
          "provider-compile.rbsz"
        checkpoint("producer artifact: " & artifactPath)
        require fileExists(artifactPath)
        let artifact = readProviderCompileArtifact(artifactPath)
        check not artifact.outputBinaryPath.isAbsolute
        check artifact.inputSources.len == 0
        check artifact.compilerCommand.len == 0
        check artifact.executionResult.output.len == 0
        let artifactBytes = readFile(artifactPath)
        for hostPath in [tempRoot / "a" / "proj", tempRoot / "ac-a",
                         repoRoot & "/"]:
          check hostPath notin artifactBytes

        let consumer = buildAs(reproBin,
          project(tempRoot / "b" / "deeper" / "still" / "proj", RecipeSource),
          tempRoot / "home-b" / "x", tempRoot / "elsewhere" / "ac-b",
          tempRoot / "b-store" / "root")
        let consumerWeak = recipeRelativeWeak(consumer.output)
        checkpoint("consumer weak=" & consumerWeak)
        if consumer.exitCode != 0 or consumerWeak != producerWeak:
          checkpoint(consumer.output)
        check consumer.exitCode == 0
        check consumerWeak == producerWeak

        # Positive control: a different recipe is a different key.
        let edited = buildAs(reproBin,
          project(tempRoot / "c" / "proj", RecipeSource & "\n# control\n"),
          tempRoot / "home-a", tempRoot / "ac-c", tempRoot / "st-a")
        let editedWeak = recipeRelativeWeak(edited.output)
        checkpoint("edited weak=" & editedWeak)
        check edited.exitCode == 0
        check editedWeak.len > 0
        check editedWeak != producerWeak
