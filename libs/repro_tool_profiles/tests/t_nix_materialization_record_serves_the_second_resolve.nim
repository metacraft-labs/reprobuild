## The stored record of a Nix tool serves the next resolution of that tool.
##
## The defect: ``resolveNixTool`` wrote its record (``.rbnm``) before the
## profile was sealed, so every record held an all-zero fingerprint and
## ``nixMaterializationProfileMatches`` refused every one of them. Two more
## of its checks refused packages a fresh resolution accepts: a package
## declared by a header or a library has no execute permission on the
## declared file, and a library's store path has no ``bin``. A refused
## record is a new evaluation, which needs Nix, its daemon and often the
## network, on a host where everything is already realised.
##
## What is asserted:
##   * the second resolution of a program, of a header package and of a
##     library without ``bin`` against one tool store starts no ``nix``
##     process, and returns the first one's profile: the same store paths,
##     file, search lists and fingerprint, so no action keyed by the tool
##     runs again;
##   * a record is still refused when a store path it names is gone, when
##     the declared file is gone or lost its execute permission, when a path
##     in the record or its search list changed, and when the tool store is
##     a copy of the one the record was written for. Each refusal has its
##     control: the same store served the tool just before;
##   * a resolution whose version probe timed out leaves no record, so the
##     next one probes again.
##
## MOCK POLICY. ``nix`` is a script, named by ``REPRO_FOREIGN_ENV_NIX``, that
## notes each start and fails. It never stands in for an answer of Nix: a
## resolution that needs one fails, which is how a refused record shows here.
## What the first resolution would have realised is given as the receipt the
## command's bootstrap graph leaves (``noteCommandGraphReceipt``), the
## production route for a tool that graph realised. The packages are plain
## directories, because a test cannot remove a path from the host's store.
## The record, its key, its checks and the tool store are the real ones.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_core/nix_receipt
import repro_interface_artifacts
import repro_test_support/reasoned_skip
import repro_test_support/scoped_env
import repro_tool_profiles

const
  NotPosixReason = "[platform N/A] Nix tools are resolved on POSIX hosts only"
  Rev = "0123456789abcdef0123456789abcdef01234567"
  NarHash = "sha256-Wp5g3mKC+QIjiO39yuiXkSMxzvH4PO4TAuEjCvyWvcI="

when defined(posix):
  type
    Fixture = object
      root, store, log: string
      outputs: seq[string]
      use: InterfaceToolUse
      env: ScopedEnv
      first: PathOnlyToolProfile

    Outcome = object
      served: bool
      starts: string
      error: string
      profile: PathOnlyToolProfile

  proc put(path, body: string; executable: bool) =
    createDir(path.parentDir)
    writeFile(path, body)
    setFilePermissions(path,
      if executable: {fpUserRead, fpUserWrite, fpUserExec}
      else: {fpUserRead, fpUserWrite})

  proc makeFixture(name, declared: string; executable: bool;
                   body = ""): Fixture =
    ## A package of two outputs, the first holding ``declared``, realised by
    ## the command's bootstrap graph.
    result.root = createTempDir("repro-t-nix-record-", "")
    result.store = result.root / "tool-store"
    result.log = result.root / "nix-starts"
    result.outputs = @[result.root / "pkgs" / (name & "-1.0"),
      result.root / "pkgs" / (name & "-1.0-data")]
    put(result.outputs[0] / declared,
      "#!/bin/sh\n" & body & "echo " & name & " 1.0\n", executable)
    put(result.outputs[0] / "lib" / "pkgconfig" / (name & ".pc"),
      "Name: " & name & "\n", false)
    put(result.outputs[1] / "share" / "data.txt", "data\n", false)
    let nix = result.root / "nix"
    put(nix, "#!/bin/sh\necho \"$*\" >> " & quoteShell(result.log) &
      "\nexit 1\n", true)
    result.env = scopedEnv({"REPRO_FOREIGN_ENV_NIX": nix})
    result.use = InterfaceToolUse(rawConstraint: name, packageSelector: name,
      executableName: declared.extractFilename,
      nixProvisioning: @[InterfaceNixProvisioning(packageName: name,
        selector: "nixpkgs#" & name, executablePath: declared,
        nixpkgsRef: "github:NixOS/nixpkgs/" & Rev, nixpkgsRev: Rev,
        nixpkgsNarHash: NarHash)])
    let receipt = nixToolProvisioningEdges(result.use, result.store,
      result.root).rootReceipt
    var entries: seq[NixReceiptEntry]
    for output in result.outputs:
      entries.add(NixReceiptEntry(storePath: output, narHash: NarHash))
    put(receipt, formatNixReceipt(entries), false)
    noteCommandGraphReceipt(receipt)

  proc resolve(f: Fixture): Outcome =
    removeFile(f.log)
    try:
      result.profile = resolveNixTool(f.use, f.store, requesterDir = f.root)
      result.served = true
    except CatchableError as err:
      result.error = err.msg
    if fileExists(f.log):
      result.starts = readFile(f.log)

  proc records(f: Fixture): seq[string] =
    for path in walkDirRec(f.store / "nix-materialization-cache"):
      result.add(path)

  proc record(f: Fixture): string =
    ## The one record the tool store holds.
    let found = f.records
    doAssert found.len == 1, "records: " & $found
    found[0]

  proc resolvedOnce(name, declared: string; executable: bool): Fixture =
    ## Resolved from the graph's receipt; the next resolution is another
    ## command's, which no graph helps.
    result = makeFixture(name, declared, executable)
    let first = result.resolve()
    doAssert first.served, "first resolution: " & first.error
    doAssert fileExists(result.record)
    result.first = first.profile
    forgetCommandGraphReceipts()

  template checkServed(f: Fixture) =
    ## A template: a failed ``check`` marks the test only from its own body.
    let second = f.resolve()
    checkpoint "second resolution: " & second.error
    checkpoint "nix starts: " & second.starts
    check second.served
    check second.starts == ""
    check second.profile.selectedStorePath == f.outputs[0]
    check second.profile.resolvedExecutablePath ==
      f.outputs[0] / f.use.nixProvisioning[0].executablePath
    for output in f.outputs:
      check output in second.profile.realizedStorePaths
    check second.profile.realizedStorePaths == f.first.realizedStorePaths
    check second.profile.cmakePrefixList == f.first.cmakePrefixList
    check second.profile.pkgConfigSearchList == f.first.pkgConfigSearchList
    check second.profile.cpathList == f.first.cpathList
    check second.profile.libraryPathList == f.first.libraryPathList
    check second.profile.profileFingerprint == f.first.profileFingerprint

suite "a Nix tool's record serves its next resolution":
  test "a program, a header package and a library start no nix again":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      for (name, declared, executable) in [("demo-tool", "bin/demo", true),
          ("demo-headers", "include/demo.h", false),
          ("demo-library", "lib/libdemo.so", false)]:
        checkpoint name
        let f = resolvedOnce(name, declared, executable)
        defer: removeDir(f.root)
        f.checkServed()

  test "a record whose realisation changed is refused":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      type Change = enum
        outputGone, fileGone, fileNotExecutable, recordChanged,
          searchListChanged, storeCopied
      for change in Change:
        checkpoint $change
        var f = resolvedOnce("demo-tool", "bin/demo", true)
        defer: removeDir(f.root)
        # The control: until the change, this store serves the tool.
        f.checkServed()
        case change
        of outputGone:
          removeDir(f.outputs[1])
        of fileGone:
          removeFile(f.outputs[0] / "bin" / "demo")
        of fileNotExecutable:
          setFilePermissions(f.outputs[0] / "bin" / "demo", {fpUserRead})
        of recordChanged:
          # A search path of the same length: the record still decodes, and
          # only its fingerprint tells.
          let bytes = readFile(f.record)
          let at = bytes.find("pkgconfig")
          require at >= 0
          var changed = bytes
          changed[at + "pkgconfig".len - 1] = 'x'
          writeFile(f.record, changed)
        of searchListChanged:
          # The fingerprint leaves the search list out, so the list is
          # compared with the one a resolution writes.
          let bytes = readFile(f.record)
          let bin = f.outputs[0] / "bin"
          var changed = bytes
          var entries = 0
          var at = bytes.find(bin)
          while at >= 0:
            if not bytes.continuesWith("/demo", at + bin.len):
              changed[at + bin.len - 1] = 'x'
              inc entries
            at = bytes.find(bin, at + 1)
          require entries == 1
          writeFile(f.record, changed)
        of storeCopied:
          let copy = f.root / "copied-store"
          copyDir(f.store, copy)
          f.store = copy
          require f.records.len == 1
        let after = f.resolve()
        checkpoint "served with: " & $after.profile.realizedStorePaths
        check not after.served

  test "a resolution whose version probe timed out leaves no record":
    when not defined(posix):
      skip(NotPosixReason)
    else:
      # The tool hangs while the file ``slow`` is there: a loaded host.
      let slow = createTempDir("repro-t-nix-record-slow-", "")
      defer: removeDir(slow)
      writeFile(slow / "slow", "")
      let f = makeFixture("demo-tool", "bin/demo", true,
        body = "[ ! -e " & quoteShell(slow / "slow") & " ] || exec sleep 60\n")
      defer: removeDir(f.root)
      let hung = f.resolve()
      checkpoint hung.error
      check hung.served
      check hung.profile.probes.len == 1
      check hung.profile.probes[0].timedOut
      check f.records.len == 0
      # The control: the same tool answers now, and is recorded.
      removeFile(slow / "slow")
      let answered = f.resolve()
      checkpoint answered.error
      check answered.served
      check answered.profile.probes.len == 1
      check not answered.profile.probes[0].timedOut
      check f.records.len == 1
      forgetCommandGraphReceipts()
