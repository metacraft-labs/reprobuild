## A Nix tool's realisation receipt names only the derivation's outputs.
##
## The defect: `runNixRealise` ran `nix build --print-out-paths` with stderr
## merged into stdout and took every line that named a store path as a
## realised output.
## On a store that has to fetch the tool's closure (any fresh store: a CI VM
## whose Nix was installed by the job, a new developer machine, a container)
## Nix first prints `these N paths will be fetched:` and one indented store
## path per closure path, on stderr. All of them went into the receipt. The
## output holding the executable was then moved first, and for `nixpkgs#gcc`
## the first path holding `bin/gcc` is the unwrapped `gcc-14.3.0`, which
## sorts before `gcc-wrapper-14.3.0`. Every consumer takes the receipt's
## first path, so the recipe compile used the unwrapped compiler and failed
## to link (`cannot find Scrt1.o`). A warm store prints no fetch list, which
## is why the existing realisation tests passed.
##
## What is asserted:
##   * against a store that has to fetch, the receipt names exactly the
##     derivation's requested outputs, the executable's output first, each
##     with the NAR hash the store holds;
##   * the parser refuses anything that is not that derivation's requested
##     outputs, including the merged text the old code read;
##   * the realisation edge is keyed under a new schema, so a record (and
##     its receipt) the old code wrote is not served: its weak fingerprint
##     and its text differ from the v2 edge's.
##
## MOCK POLICY. The store paths are real: the test adds them to this host's
## Nix store (`nix-store --add`), so the executable check reads real
## directories and the NAR hashes come from the real store through the real
## `nix path-info`. Only `nix build` is answered by a script, which stands in
## for Nix on a COLD store: it prints the fetch list on stderr, as Nix does,
## and the result on stdout, in the shape this host's Nix prints it for
## `--json` and for `--print-out-paths` (measured on nixos-ci-bare-002, Nix
## 2.34.8, 2026-12-05). Every other subcommand is handed to the real `nix`.
## A real cold store (`NIX_REMOTE=local?root=<empty dir>`) has to download
## the closure from a binary cache, which is network-bound and hundreds of
## MiB for `nixpkgs#gcc`; the release smoke
## (`scripts/release/smoke_release_dev_exec.sh` against an empty store)
## exercises that end to end instead.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, options, os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/nix_realise
import repro_core/nix_receipt
import repro_interface_artifacts
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  NoNixReason = "[host N/A] no nix on PATH; the store paths are real"
  Executable = "bin/gcc"
  # A derivation path of the right shape. `nix build` is answered by the
  # script, so the derivation itself is never read.
  Drv = "/nix/store/00000000000000000000000000000000-gcc-wrapper-14.3.0.drv"
  OldSchema = "reprobuild.nix-tool-provision.v2"

proc exe(path, body: string) =
  createDir(path.parentDir)
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc addToStore(scratch, name: string; files: openArray[string]): string =
  ## A real store path named `name` holding `files` (executables), added to
  ## this host's store.
  let dir = scratch / "add" / name
  for file in files:
    exe(dir / file, "#!/bin/sh\necho " & name & "\n")
  let nixStore = findExe("nix").parentDir / "nix-store"
  let (output, code) = execCmdEx(quoteShellCommand([nixStore, "--add", dir]))
  doAssert code == 0, output
  result = output.strip().splitLines()[^1].strip()
  doAssert result.startsWith("/nix/store/") and result.endsWith("-" & name),
    result

type Fixture = object
  root: string
  unwrapped, glibc, wrapper, wrapperMan: string
  fakeNix: string

proc makeFixture(): Fixture =
  result.root = createTempDir("repro-t-realise-outputs-", "")
  let scratch = result.root / "scratch"
  result.unwrapped = addToStore(scratch, "gcc-14.3.0", [Executable])
  result.glibc = addToStore(scratch, "glibc-2.40-66", ["lib/ld-linux"])
  result.wrapper = addToStore(scratch, "gcc-wrapper-14.3.0", [Executable])
  result.wrapperMan = addToStore(scratch, "gcc-wrapper-14.3.0-man",
    ["share/man/man1/gcc"])
  # Nix on a cold store: the derivation it builds and the paths it fetches,
  # sorted by name as Nix sorts them, and the copy lines, all on stderr; the
  # result on stdout. `^*` asks for both outputs, `^out` for one.
  let fetched = [result.unwrapped, result.glibc, result.wrapperMan,
    result.wrapper]
  var stderrText = "this derivation will be built:\n  " & Drv & "\n" &
    "these 4 paths will be fetched (0.4 MiB download, 1.1 MiB unpacked):\n"
  for path in fetched:
    stderrText.add("  " & path & "\n")
  for path in fetched:
    stderrText.add("copying path '" & path &
      "' from 'https://cache.nixos.org'...\n")
  # What the script prints, in files beside it: a store path, a JSON
  # document and the progress text are then never shell-quoted.
  let answers = result.root / "answers"
  createDir(answers)
  writeFile(answers / "progress", stderrText)
  writeFile(answers / "out.json",
    $(%*[{"drvPath": Drv, "outputs": {"out": result.wrapper}}]) & "\n")
  writeFile(answers / "all.json", $(%*[{"drvPath": Drv, "outputs": {
    "man": result.wrapperMan, "out": result.wrapper}}]) & "\n")
  writeFile(answers / "out.paths", result.wrapper & "\n")
  writeFile(answers / "all.paths", result.wrapperMan & "\n" &
    result.wrapper & "\n")
  result.fakeNix = result.root / "bin" / "nix"
  exe(result.fakeNix, """#!/bin/sh
answers=""" & quoteShell(answers) & """

for a in "$@"; do
  if [ "$a" = build ]; then
    which=out
    for b in "$@"; do last="$b"; done
    case "$last" in *'^*') which=all ;; esac
    cat "$answers/progress" >&2
    for b in "$@"; do
      case "$b" in
        --json) cat "$answers/$which.json"; exit 0 ;;
        --print-out-paths) cat "$answers/$which.paths"; exit 0 ;;
      esac
    done
    exit 0
  fi
done
exec """ & quoteShell(findExe("nix")) & """ "$@"
""")

proc realise(f: Fixture; outputs: string): seq[NixReceiptEntry] =
  let drvFile = f.root / "drv-path"
  let outputsFile = f.root / "outputs"
  writeFile(drvFile, Drv)
  writeFile(outputsFile, outputs)
  let receipt = f.root / "receipt" / outputs.replace("*", "all")
  check runNixRealise(drvFile, outputsFile, Executable, receipt,
    f.fakeNix) == 0
  parseNixReceipt(readFile(receipt))

proc paths(entries: seq[NixReceiptEntry]): seq[string] =
  for entry in entries:
    result.add(entry.storePath)

suite "a Nix realisation's receipt names only the derivation's outputs":
  test "a store that has to fetch the closure: exactly the output":
    if findExe("nix").len == 0:
      skip(NoNixReason)
    else:
      let f = makeFixture()
      defer: removeDir(f.root)
      let entries = realise(f, "out")
      checkpoint entries.paths.join("\n")
      # The wrapper, and nothing Nix fetched on the way.
      check entries.paths == @[f.wrapper]
      check f.unwrapped notin entries.paths
      check nixReceiptBindsEveryOutput(entries)

  test "every requested output, the executable's first, nothing fetched":
    if findExe("nix").len == 0:
      skip(NoNixReason)
    else:
      let f = makeFixture()
      defer: removeDir(f.root)
      let entries = realise(f, "*")
      checkpoint entries.paths.join("\n")
      check entries.paths == @[f.wrapper, f.wrapperMan]
      check nixReceiptBindsEveryOutput(entries)

  test "the parser refuses anything but the derivation's requested outputs":
    let wrapper = "/nix/store/11111111111111111111111111111111-gcc-wrapper-14.3.0"
    let man = "/nix/store/22222222222222222222222222222222-gcc-wrapper-14.3.0-man"
    let unwrapped = "/nix/store/33333333333333333333333333333333-gcc-14.3.0"
    proc built(outputs: JsonNode; drv = Drv): string =
      $(%*[{"drvPath": drv, "outputs": outputs}])
    # The positive controls.
    check nixBuildOutputPaths(built(%*{"out": wrapper}), Drv, "out") ==
      @[wrapper]
    check nixBuildOutputPaths(built(%*{"man": man, "out": wrapper}), Drv,
      "*") == @[man, wrapper]
    check nixBuildOutputPaths(built(%*{"man": man, "out": wrapper}), Drv,
      "out,man") == @[man, wrapper]
    let refused = [
      # What the old code read: progress and the fetch list, merged.
      ("merged text", "these 2 paths will be fetched:\n  " & unwrapped &
        "\n  " & wrapper & "\n" & wrapper & "\n", "out"),
      ("a closure path as the output", built(%*{"out": unwrapped}), "out"),
      ("another derivation's result", built(%*{"out": wrapper},
        "/nix/store/44444444444444444444444444444444-gcc-14.3.0.drv"),
        "out"),
      ("an output not requested", built(%*{"man": man, "out": wrapper}),
        "out"),
      ("a requested output missing", built(%*{"out": wrapper}), "out,man"),
      ("no outputs", built(newJObject()), "*"),
      ("a path inside an output", built(%*{"out": wrapper & "/bin/gcc"}),
        "out"),
      ("two results", $(%*[{"drvPath": Drv, "outputs": {"out": wrapper}},
        {"drvPath": Drv, "outputs": {"out": wrapper}}]), "out")]
    for (what, json, outputs) in refused:
      checkpoint what
      expect ValueError:
        discard nixBuildOutputPaths(json, Drv, outputs)

  test "a record of the old realisation edge is not served":
    # A v2 record was written by the parser above; on a host whose first
    # realisation was cold, its receipt names the unwrapped compiler first.
    # The engine finds a record by the edge's weak fingerprint and its key
    # text, so neither may be the v2 edge's.
    if findExe("nix").len == 0:
      skip(NoNixReason)
    else:
      let root = createTempDir("repro-t-realise-key-", "")
      defer: removeDir(root)
      let setting = NixRealiseSetting(systemSandbox: nsmTrue,
        clientSandbox: nsmTrue, daemonVersion: "measured")
      let use = InterfaceToolUse(rawConstraint: "gcc",
        packageSelector: "gcc", executableName: "gcc",
        nixProvisioning: @[InterfaceNixProvisioning(packageName: "gcc",
          selector: "nixpkgs#gcc", executablePath: Executable)])
      let edges = nixToolProvisioningEdges(use, root / "tool-store", root,
        realiseSetting = some(setting))
      let edge = edges.actions[^1]
      let spec = parseJson(edge.builtinText)
      proc weakText(schema: string): string =
        schema & "\0nix-realise\0" & nixRealiseKeyText(setting) & "\0" &
          spec["executable"].getStr() & "\0" & spec["drvPathFile"].getStr() &
          "\0" & spec["outputsFile"].getStr()
      # The edge's weak fingerprint as the engine's own constructor mixes it
      # (argv, working directory, environment and its isolation, governing
      # lock) over the caller's text.
      proc keyed(schema: string): typeof(edge.weakFingerprint) =
        action(edge.id, edge.argv,
          governingLockIdentity = edge.governingLockIdentity, cwd = edge.cwd,
          env = edge.env, envPassthrough = edge.envPassthrough,
          scratchEnv = edge.scratchEnv,
          isolateHostEnvironment = edge.isolateHostEnvironment,
          weakFingerprint = weakFingerprintFromText(weakText(schema))
        ).weakFingerprint
      # The control: over its own schema, this reproduces the edge's weak
      # fingerprint, so the comparison below is about the schema alone.
      check edge.weakFingerprint == keyed(spec["schema"].getStr())
      check spec["schema"].getStr() != OldSchema
      check edge.weakFingerprint != keyed(OldSchema)
