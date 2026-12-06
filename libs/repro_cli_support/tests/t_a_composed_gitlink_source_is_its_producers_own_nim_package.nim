## A composed gitlink source artifact is its producer's own Nim package.
##
## A ``sourceGitlinks`` producer is handed to a consumer as an owned copy
## (``composeGitlinkSourceArtifact``, Cross-Repo-Source-Consumption
## §4.2a.2a) placed under the consumer's checkout, in
## ``<consumer>/.repro/cross-repo-producers/.source-artifacts/``. Nim assigns
## a module to the package of the nearest ``.nimble`` above it. The copy held
## only the exported root (``src``) and the gitlinks, so that nearest
## ``.nimble`` was the CONSUMER's: the producer's modules compiled as the
## consumer's package, and a consumer ``--styleCheck:usages
## --styleCheck:error`` (which checks only the main package) failed on the
## producer's code. isonim-tui consuming isonim died on
## ``yoga_bindings.nim(31,3) 'passC' should be: 'passc'``.
##
## Properties asserted, each separately falsifiable:
##
##   1. the composed artifact holds the producer's ``.nimble`` at the
##      producer's own place above the exported root, byte-identical;
##   2. the real Nim compiler, run as the consumer's style gate
##      (``--styleCheck:usages --styleCheck:error``) with the artifact's
##      exported root on ``--path``, accepts the consumer: the producer's
##      ``{.passC.}`` is the producer's own style, not the consumer's;
##   3. the ``.nimble`` is part of the artifact's identity: changing only the
##      producer's ``.nimble`` changes the descriptor, the artifact is
##      recomposed (not reused) and carries the new bytes.
##
## Positive control for (2): the same compile with the producer's modules
## placed under the consumer WITHOUT a ``.nimble`` of their own fails with
## the misattributed style error, so the gate in (2) discriminates.
##
## Test-double policy: NO mocks. Real ``git`` repositories with a real
## gitlink (an initialized develop view, so no fetch is needed; the acquire
## callback refuses), the production composition, and the real ``nim``.
## Requires ``git`` and ``nim`` on PATH; it fails rather than skips.

import std/[os, osproc, strutils, unittest]

import repro_project_dsl
import repro_cli_support/producer_gitlink_sources

const producerNimble = "version = \"0.1.0\"\nauthor = \"prod\"\n"
const producerNimbleEdited = "version = \"0.2.0\"\nauthor = \"prod\"\n"

# ``passC`` is the producer's spelling; Nim's canonical spelling is
# ``passc``, so a style check that treats this module as the consumer's
# package refuses it, exactly as isonim's yoga_bindings.nim was refused.
const producerModule = """
{.passC: "-DPROD_STYLE_MARKER".}
const vendorText* = staticRead(currentSourcePath()[0 .. ^(len("prod.nim") + 1)] &
  "prod/vend/vendor.txt")
"""

const consumerApp = "import prod\necho vendorText\n"

proc q(value: string): string = quoteShell(value)

var gitBin = ""

proc git(repo: string; args: varargs[string]): string =
  var cmd = q(gitBin) & " -C " & q(repo) &
    " -c user.email=nimble-copy@example.invalid -c user.name=NimbleCopy" &
    " -c commit.gpgsign=false"
  for a in args:
    cmd.add(" ")
    cmd.add(q(a))
  let r = execCmdEx(cmd, options = {poUsePath, poStdErrToStdOut})
  doAssert r.exitCode == 0, "git " & args.join(" ") & " in " & repo &
    " failed: " & r.output
  r.output.strip()

proc newRepo(dir: string) =
  createDir(dir)
  discard git(dir, "init", "--quiet")

proc commitAll(dir, message: string): string =
  discard git(dir, "add", "-A")
  discard git(dir, "commit", "--quiet", "--allow-empty", "-m", message)
  git(dir, "rev-parse", "HEAD")

proc styleGate(nimBin, app, nimPath: string): tuple[code: int; output: string] =
  ## The consumer's style gate: the options isonim-tui's config.nims sets,
  ## with only the producer's exported root on the path.
  let cmd = q(nimBin) & " check --skipUserCfg --skipParentCfg --hints:off" &
    " --styleCheck:usages --styleCheck:error --path:" & q(nimPath) & " " &
    q(app)
  let r = execCmdEx(cmd, options = {poUsePath, poStdErrToStdOut},
    workingDir = app.parentDir)
  (r.exitCode, r.output)

suite "a composed gitlink source keeps its producer's Nim package":
  test "t_a_composed_gitlink_source_is_its_producers_own_nim_package":
    gitBin = findExe("git")
    let nimBin = findExe("nim")
    require gitBin.len > 0
    require nimBin.len > 0
    let scratch = absolutePath(getTempDir() / ("nimble-copy-" &
      $getCurrentProcessId()))
    removeDir(scratch)
    createDir(scratch)
    defer:
      # The composed artifact is read-only by design.
      discard execCmdEx("chmod -R u+w " & q(scratch))
      removeDir(scratch)

    let vendor = scratch / "remotes/vendorlib"
    newRepo(vendor)
    writeFile(vendor / "vendor.txt", "VENDORED\n")
    let selected = commitAll(vendor, "vendor")

    # The producer: its own .nimble at the repository root, the exported
    # root `src`, and a gitlink `src/prod/vend` initialized as a develop view.
    let producer = scratch / "prod"
    newRepo(producer)
    writeFile(producer / "prod.nimble", producerNimble)
    createDir(producer / "src/prod")
    writeFile(producer / "src/prod.nim", producerModule)
    writeFile(producer / ".gitmodules", "[submodule \"src/prod/vend\"]\n" &
      "\tpath = src/prod/vend\n\turl = " & vendor & "\n")
    discard git(producer, "add", "-A")
    discard git(producer, "update-index", "--add", "--cacheinfo",
      "160000," & selected & ",src/prod/vend")
    # Commit the index as staged: `add -A` would drop the gitlink entry,
    # whose directory does not exist yet.
    discard git(producer, "commit", "--quiet", "-m", "producer")
    discard git(producer, "-c", "protocol.file.allow=always", "clone",
      "--quiet", vendor, producer / "src/prod/vend")
    discard git(producer / "src/prod/vend", "checkout", "--quiet",
      "--detach", selected)

    # The consumer: its own .nimble, the artifact inside its checkout where
    # the engine composes it.
    let consumer = scratch / "consumer"
    createDir(consumer / "src")
    writeFile(consumer / "consumer.nimble", "version = \"1.0.0\"\n")
    writeFile(consumer / "src/app.nim", consumerApp)
    let artifactDir = consumer / ".repro/cross-repo-producers" /
      ".source-artifacts/prod/prod"
    createDir(artifactDir.parentDir)

    let requirements = @[GitlinkSourceRequirement(relativePath: "src/prod/vend")]
    let noAcquire = proc (name, url, commit: string): string =
      raise newException(OSError, "no acquisition expected: " & url)

    var composed = composeGitlinkSourceArtifact("prod", "prod", producer,
      "src", requirements, artifactDir, noAcquire)
    check composed.exportedRoot == artifactDir / "src"
    check fileExists(composed.exportedRoot / "prod/vend/vendor.txt")

    # 1. The producer's .nimble is in the artifact, at its own place.
    let copiedNimble = artifactDir / "prod.nimble"
    check fileExists(copiedNimble)
    if fileExists(copiedNimble):
      check readFile(copiedNimble) == producerNimble

    # 2. The consumer's style gate accepts the consumer compiled against the
    # artifact: the producer's modules are the producer's package.
    let gate = styleGate(nimBin, consumer / "src/app.nim",
      composed.exportedRoot)
    checkpoint("style gate against the composed artifact: " & gate.output)
    check gate.code == 0
    check not gate.output.contains("should be")

    # Positive control: the producer's module under the consumer with no
    # .nimble of its own is checked as the consumer's and refused.
    let bare = consumer / ".repro/bare-copy/src"
    createDir(bare)
    writeFile(bare / "prod.nim", producerModule)
    createDir(bare / "prod/vend")
    writeFile(bare / "prod/vend/vendor.txt", "VENDORED\n")
    let control = styleGate(nimBin, consumer / "src/app.nim", bare)
    checkpoint("positive control: " & control.output)
    check control.code != 0
    check control.output.contains("'passC' should be: 'passc'")

    # 3. The .nimble is part of the artifact's identity.
    let firstDescriptor = composed.descriptor
    check firstDescriptor.contains("package-file path=prod.nimble")
    let again = composeGitlinkSourceArtifact("prod", "prod", producer,
      "src", requirements, artifactDir, noAcquire)
    check again.reused
    check again.descriptor == firstDescriptor
    # Only the .nimble changes: same HEAD, same exported tree, same gitlinks.
    writeFile(producer / "prod.nimble", producerNimbleEdited)
    composed = composeGitlinkSourceArtifact("prod", "prod", producer,
      "src", requirements, artifactDir, noAcquire)
    check not composed.reused
    check composed.descriptor != firstDescriptor
    if fileExists(copiedNimble):
      check readFile(copiedNimble) == producerNimbleEdited
