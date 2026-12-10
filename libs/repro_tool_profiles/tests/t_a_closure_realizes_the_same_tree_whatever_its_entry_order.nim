## A closure realizes the same tree whatever order its manifest lists the
## entries in.
##
## A tarball record may name a closure manifest: further pinned archives
## that realize unpacks into the prefix, each under a destination of its
## own. Destinations nest in the ordinary npm layout (`node_modules/a`, and
## `node_modules/a/node_modules/b` inside it). Reordering the lines of a
## manifest does not change the closure's contribution to the shared cache
## key, so the realized tree must not depend on that order either: a nested
## entry keeps its files whichever line comes first, and when two entries
## would put a file at the same path the realize fails and says which two
## entries collided, rather than letting one silently replace the other.
##
## What is asserted, through the real tarball provisioning edge
## (`resolveTarballTool`), the real closure-manifest parser, the real
## `verifiedDownload` and the real extractor:
##
##   * a manifest that lists the nested entry before its ancestor still
##     realizes the nested entry's files;
##   * the trees realized from a manifest and from its reordering are equal;
##   * two entries that place the same file are refused, and the refusal
##     names both entries (by archive or by destination).
##
## Control: the manifest in ancestors-first order realizes both entries'
## files, so a red first case cannot come from the fixture.
##
## No mocks. The archives are real `tar.gz` files on local disk, built once
## per case, and fetched through `file://` URLs by the same
## `verifiedDownload` a registry URL goes through (checksum verified, store
## download cache), so nothing touches the network. Each realization gets
## its own store root, so neither can be served from the other's prefix: the
## trees compared are each manifest's own.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_tool_profiles

proc cleanup(root: string) =
  for p in walkDirRec(root, yieldFilter = {pcFile, pcDir}):
    try: setFilePermissions(p, {fpUserRead, fpUserWrite, fpUserExec})
    except OSError: discard
  removeDir(root)

proc npmTarball(root, name: string;
                files: openArray[(string, string)]): string =
  ## A `package/`-rooted gzip tarball, the shape npm publishes and the
  ## three-field manifest line describes (one stripped component).
  let source = root / "src" / name
  for (rel, body) in files:
    createDir(parentDir(source / "package" / rel))
    writeFile(source / "package" / rel, body)
    if rel.startsWith("bin/"):
      setFilePermissions(source / "package" / rel,
        {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpGroupExec,
         fpOthersRead, fpOthersExec})
  result = root / (name & ".tgz")
  let tar = findExe("tar")
  doAssert tar.len > 0, "tar is required to build the fixture archives"
  let packed = execCmdEx(quoteShellCommand([tar, "-czf", result, "-C",
    source, "package"]))
  doAssert packed.exitCode == 0, packed.output

proc line(destination, archive: string): string =
  destination & " " & fileSha256Hex(archive) & " file://" & archive

proc closureUse(primary, manifest: string): InterfaceToolUse =
  ## A tool whose primary archive (built once per case) holds its
  ## executable, and whose closure is the manifest at ``manifest``.
  var record = InterfaceTarballProvisioning(url: "file://" & primary,
    sha256: fileSha256Hex(primary), archiveType: "tar.gz",
    executablePath: "bin/closure-tool", stripComponents: 1,
    cpu: "any", os: "any", packageId: "closure-tool@1",
    closureManifest: manifest)
  record.detail.version = "1"
  InterfaceToolUse(rawConstraint: "closure-tool",
    packageSelector: "closure-tool", executableName: "closure-tool",
    tarballProvisioning: @[record])

proc treeOf(prefix: string): seq[string] =
  ## Every file under the prefix's `node_modules`, with its content.
  let top = prefix / "node_modules"
  if not dirExists(top):
    return
  for path in walkDirRec(top):
    result.add(relativePath(path, prefix).replace('\\', '/') & " = " &
      readFile(path).strip())
  result.sort()

suite "a closure realizes the same tree whatever its entry order":
  setup:
    let savedCache = getEnv("REPRO_CACHE_DISABLE")
    putEnv("REPRO_CACHE_DISABLE", "1")
    let root = createTempDir("repro-closure-order-", "")
    let primary = npmTarball(root, "closure-tool",
      [("bin/closure-tool", "#!/bin/sh\necho closure-tool\n")])
    let ancestor = npmTarball(root, "a", [("package.json", "{\"name\":\"a\"}")])
    let nested = npmTarball(root, "b", [("index.js", "module.exports = 'b'")])
    let ancestorLine = line("node_modules/a", ancestor)
    let nestedLine = line("node_modules/a/node_modules/b", nested)

    proc realize(name: string; lines: openArray[string]): string =
      ## Realize the closure-tool with a manifest of ``lines`` (in this
      ## order) into a store of its own; the realized prefix.
      let manifest = root / (name & ".manifest")
      writeFile(manifest, lines.join("\n") & "\n")
      resolveTarballTool(closureUse(primary, manifest),
        root / ("store-" & name)).selectedStorePath
  teardown:
    cleanup(root)
    if savedCache.len > 0: putEnv("REPRO_CACHE_DISABLE", savedCache)
    else: delEnv("REPRO_CACHE_DISABLE")

  test "control: ancestors first realizes both entries' files":
    let prefix = realize("ancestor-first", [ancestorLine, nestedLine])
    checkpoint "realized tree:\n" & treeOf(prefix).join("\n")
    check fileExists(prefix / "node_modules/a/package.json")
    check fileExists(prefix / "node_modules/a/node_modules/b/index.js")

  test "a nested entry listed before its ancestor keeps its files":
    let prefix = realize("nested-first", [nestedLine, ancestorLine])
    checkpoint "realized tree:\n" & treeOf(prefix).join("\n")
    check fileExists(prefix / "node_modules/a/package.json")
    check fileExists(prefix / "node_modules/a/node_modules/b/index.js")

  test "a manifest and its reordering realize equal trees":
    let forward = realize("forward", [ancestorLine, nestedLine])
    let reversed = realize("reversed", [nestedLine, ancestorLine])
    checkpoint "ancestors first:\n" & treeOf(forward).join("\n")
    checkpoint "nested first:\n" & treeOf(reversed).join("\n")
    check treeOf(forward).len > 0
    check treeOf(forward) == treeOf(reversed)

  test "two entries that place the same file are refused, naming both":
    # The ancestor's archive carries the nested package's file itself, at
    # the path the nested entry places it.
    let clashing = npmTarball(root, "a-bundled", [
      ("package.json", "{\"name\":\"a\"}"),
      ("node_modules/b/index.js", "module.exports = 'bundled in a'")])
    let clashingLine = line("node_modules/a", clashing)
    var message = ""
    try:
      discard realize("clash", [clashingLine, nestedLine])
    except CatchableError as error:
      message = error.msg
    checkpoint "refusal: " & (if message.len > 0: message else: "<none>")
    check message.len > 0
    # Each entry may be named by its archive or by its destination. The
    # nested destination contains the ancestor's, so the ancestor counts as
    # named by destination only where it appears on its own.
    let nestedNamed = "b.tgz" in message or
      "node_modules/a/node_modules/b" in message
    let ancestorNamed = "a-bundled.tgz" in message or
      message.replace("node_modules/a/node_modules/b", "").contains(
        "node_modules/a")
    check nestedNamed
    check ancestorNamed
