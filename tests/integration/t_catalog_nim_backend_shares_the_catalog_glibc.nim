## A shared library the catalog's `nim` builds can be preloaded into the
## catalog's own tools.
##
## ## The defect this protects against
##
## Found in io-mon's preload tests, which failed under `repro test` on
## Linux. An action that declares `nim`, `gcc` and a coreutils tool under
## `--tool-provisioning=nix` gets all three from the stdlib catalog. The
## catalog's `gcc` and `coreutils` come from the canonical nixpkgs snapshot
## (glibc 2.40). Its `nim` came from another snapshot (the one carrying Nim
## 2.2.10), and nixpkgs' Nim wrapper fixes its backend C compiler to its own
## snapshot's (`--set-default CC <gcc 15 over glibc 2.42>`). With no `CC` in
## the action's environment, `nim c --app:lib` therefore linked the library
## against glibc 2.42's `libm` / `libdl` / `libpthread`, and preloading it
## into the catalog's `true` failed:
##
##   true: .../glibc-2.40-66/lib/libc.so.6: version `GLIBC_ABI_DT_X86_64_PLT'
##   not found (required by .../glibc-2.42-61/lib/libm.so.6)
##
## The expected behaviour: the catalog tools one action receives through
## the `nix` channel share one glibc.
##
## ## What is exercised, and what is mocked
##
## Nothing is mocked. The three arms are read from the registered catalog
## packages, exactly as `uses:` projects them, and realized with the host's
## Nix. The realization here calls `nix build` / `nix-build` directly rather
## than through the engine's provisioning edge: what is under test is WHAT
## the arms realize, and the provisioning edge (covered by
## `t_nix_tool_resolution_is_a_provisioning_edge`) would add a private Nix
## daemon helper without changing a byte of the store paths. The compile and
## the preload run with an environment holding only the three tools' `bin`
## directories on `PATH` and no `CC`: what an action that declares those
## tools gets when nothing above it sets `CC`. Two other channels can still
## hand such an action a `CC` and are not what this file tests: a package's
## dev environment (`dev_env_run_edges` withholds the build-tool selection
## variables from a hermetic-`PATH` edge, covered by
## `t_run_edge_dev_env_merge_and_key`), and the caller's own environment,
## which the launch does not yet remove.
## `LD_BIND_NOW=1` resolves every versioned reference at load, as io-mon's
## test does.
##
## ## Skips, each announced
##
## Not x86_64 / aarch64 Linux, or `nix` not on `PATH`. The first run builds
## Nim 2.2.10 from source with the canonical snapshot (a few minutes).

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_core/process_streams
import repro_interface_artifacts
import repro_home_apply/package_catalog
# Imported for their ``package`` blocks, which register the catalog records
# ``profileToolUse`` projects; ``nim`` and ``true`` are not linked otherwise.
{.push warning[UnusedImport]: off.}
import repro_dsl_stdlib/packages/nim
import repro_dsl_stdlib/packages/host_system_tools
{.pop.}
import repro_test_support/reasoned_skip

const LibrarySource = """
import std/math

proc catalog_glibc_probe(x: cdouble): cdouble {.exportc, dynlib, cdecl.} =
  sqrt(x) + pow(x, 0.5)
"""

proc realize(arm: InterfaceNixProvisioning): string =
  ## The store path a catalog `nixPackage` arm realizes. Two shapes occur in
  ## the stdlib: a stdlib expression (`expressionFile`) and a pinned nixpkgs
  ## attribute (`nixpkgs#<attr>` with `nixpkgsRev`).
  var argv: seq[string]
  if arm.expressionFile.len > 0:
    argv = @["nix-build", "--no-out-link", arm.expressionFile]
  else:
    doAssert arm.selector.startsWith("nixpkgs#"),
      "unexpected arm shape: " & arm.selector
    doAssert arm.nixpkgsRev.len > 0
    argv = @["nix", "--extra-experimental-features", "nix-command flakes",
      "build", "--no-link", "--print-out-paths",
      "github:NixOS/nixpkgs/" & arm.nixpkgsRev & "#" &
        arm.selector["nixpkgs#".len .. ^1]]
  let (output, code) = execCmdEx(quoteShellCommand(argv))
  checkpoint(argv.join(" ") & " -> " & $code)
  if code != 0:
    checkpoint(output)
    raise newException(OSError, "realizing " & arm.selector & " failed")
  for line in output.splitLines():
    if line.startsWith("/nix/store/"):
      result = line.strip()
  doAssert result.len > 0, "no store path in: " & output

proc toolBinDir(packageId: string): string =
  let (useDef, known) = profileToolUse(packageId)
  doAssert known, "no catalog package " & packageId
  doAssert useDef.nixProvisioning.len >= 1
  let arm = useDef.nixProvisioning[0]
  let executable = realize(arm) / arm.executablePath
  checkpoint(packageId & " -> " & executable)
  doAssert fileExists(executable), executable
  executable.parentDir

suite "catalog nim builds over the catalog's glibc":
  test "a library nim builds with no CC preloads into the catalog's true":
    when not defined(linux) or not (defined(amd64) or defined(arm64)):
      skip("the defect is a glibc mix of Linux Nix realizations")
    else:
      if findExe("nix").len == 0 or findExe("nix-build").len == 0:
        skip("nix is not on PATH")
      else:
        let nimBin = toolBinDir("nim")
        let gccBin = toolBinDir("gcc")
        let trueBin = toolBinDir("true")
        let dir = createTempDir("repro-catalog-glibc-", "")
        defer: removeDir(dir)
        let source = dir / "probe_library.nim"
        let library = dir / "libprobe_library.so"
        writeFile(source, LibrarySource)
        # The action's environment: its tools on PATH, a scratch HOME, and
        # no CC (nothing in the action declares one).
        var env = newStringTable(modeCaseSensitive)
        env["PATH"] = [nimBin, gccBin, trueBin].join($PathSep)
        env["HOME"] = dir / "home"
        env["TMPDIR"] = dir
        createDir(dir / "home")
        let nimExe = nimBin / "nim"
        let build = startProcess(nimExe, workingDir = dir,
          args = ["c", "--hints:off", "--app:lib", "--threads:on",
            "-d:release", "--nimcache:" & (dir / "cache"),
            "--out:" & library, source],
          env = env, options = {poStdErrToStdOut})
        let buildOutput = drainStream(build.outputStream)
        let buildCode = build.waitForExit()
        build.close()
        checkpoint("nim c -> " & $buildCode & "\n" & buildOutput)
        require buildCode == 0
        if findExe("readelf").len > 0:
          let (dynamic, _) = execCmdEx(quoteShellCommand(
            [findExe("readelf"), "-d", library]))
          checkpoint("library dynamic section:\n" & dynamic)

        env["LD_PRELOAD"] = library
        env["LD_BIND_NOW"] = "1"
        let run = startProcess(trueBin / "true", workingDir = dir,
          env = env, options = {poStdErrToStdOut})
        let output = drainStream(run.outputStream)
        let code = run.waitForExit()
        run.close()
        checkpoint("LD_PRELOAD=" & library & " true -> " & $code & "\n" &
          output)
        check "GLIBC" notin output
        check code == 0
