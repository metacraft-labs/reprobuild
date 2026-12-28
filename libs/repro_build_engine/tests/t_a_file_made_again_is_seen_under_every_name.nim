## A file an action makes again is seen by every action that reads it, whatever
## name the reader has for it and wherever it stands in the graph's list
## (Incremental-Invalidation.md, "Rebuild Decision Model").
##
## The check made before a build ("is everything up to date?") looks at inputs
## in the order of that list, and the build goes on with what it saw. A reader
## listed before the action that makes its input is looked at while the old
## file stands there; it may not be judged by that later.
##
## MOCK POLICY: NO MOCKS. The real `runBuild` over real files. One case hands
## the engine a monitor report that io-mon's own encoder wrote, with the record
## io-mon emits for the source of a rename; no monitor runs here.

import std/[os, unittest]

import repro_build_engine
import repro_hash
import repro_core
import repro_local_store
import io_mon/[types, writer, capabilities]

let TmpDir = absolutePath("build/test-tmp/t_a_file_made_again_is_seen_under_every_name-" &
  $getCurrentProcessId())

proc weak(id: string): ContentDigest =
  casDigest(id.toOpenArrayByte(0, id.high), domain = hdActionFingerprint)

proc copyAction(project, id, input, output: string;
                policy: FileFingerprintPolicy;
                deps: seq[string] = @[]): BuildAction =
  BuildAction(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakCopyFile, id: id, deps: deps, inputs: @[input],
    outputs: @[project / output], cwd: project, cacheable: true,
    actionCachePolicy: policy, weakFingerprint: weak(id))

proc build(project: string; actions: seq[BuildAction];
           portable = false): BuildRunResult =
  # Without a portable identity, as with REPRO_PORTABLE_CACHE=0 or in a graph
  # without a content-checked action, the check before the build is made.
  # With one, as `repro` sets it up by default, it is not.
  var config = defaultBuildEngineConfig(project.parentDir / "cache")
  config.maxParallelism = 1
  config.bypassRunQuota = true
  config.rebuildMissingOutputsOnCacheHit = true
  config.filesystemRoots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked)]
  if portable:
    config.portableRoots = config.filesystemRoots
    config.portableLookup = true
    config.portableContentCheckedOnly = true
  result = runBuild(graph(actions, newSeq[BuildPool]()), config)
  for r in result.results:
    checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched & " " &
      r.reason)
  for r in result.results:
    require r.status in {asSucceeded, asCacheHit, asUpToDate}

proc readFileOr(path: string): string =
  if fileExists(path): readFile(path) else: ""

proc launched(run: BuildRunResult; id: string): bool =
  for r in run.results:
    if r.id == id:
      return r.launched
  raise newException(KeyError, "no result for " & id)

proc writeReport(path, observed, detail: string) =
  ## A monitor's report with one read in it.
  var records = profileRecords(defaultHooksMonitorProfile())
  records.add(MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
    osPid: 4242, threadId: 4242, path: observed, detail: detail))
  let encoded = encodeCanonical(records)
  let handle = open(path, fmWrite)
  doAssert handle.writeBuffer(addr encoded[0], encoded.len) == encoded.len
  handle.close()

proc reportPolicy(path: string): DependencyGatheringPolicy =
  DependencyGatheringPolicy(kind: dgRecognizedFormat,
    completeness: decComplete, recognizedReports: @[
      RecognizedDependencyReportSpec(
        formatName: DependencyFormatName(IomonFormatName),
        outputs: @[ExpectedDependencyFile(logicalName: "iomon", path: path,
          required: true)], completeness: decComplete)])

suite "a file made again is seen under every name":

  setup:
    if dirExists(TmpDir):
      removeDir(TmpDir)
    createDir(TmpDir)

  for (name, header) in [("its own name", "/gen/x.h"),
                         ("a parent walk", "/src/../gen/x.h"),
                         ("a linked directory", "/inc/x.h")]:
    when defined(windows):
      # Making a link needs a privilege there.
      if name == "a linked directory":
        continue
    for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
      for readerFirst in [false, true]:
        test name & ", " & $policy & ", the reader listed " &
            (if readerFirst: "first" else: "last"):
          let p = TmpDir / "proj"
          for d in ["gen", "src", "out"]:
            createDir(p / d)
          when not defined(windows):
            createSymlink("gen", p / "inc")
          proc run(value: string): BuildRunResult =
            writeFile(p / "gen.in", value)
            let generate = copyAction(p, "generate", p / "gen.in", "gen/x.h",
              policy)
            let use = copyAction(p, "use", p & header, "out/use.txt", policy,
              @["generate"])
            build(p, if readerFirst: @[use, generate] else: @[generate, use])
          discard run("1\n")
          # Nothing changed: both are up to date.
          let same = run("1\n")
          check not same.launched("use")
          let changed = run("two\n")
          check changed.launched("generate")
          check changed.launched("use")
          check readFile(p / "out" / "use.txt") == "two\n"

  for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
    test "what changed is listed last, " & $policy:
      # The generator, its reader, then what makes the generator's input. Only
      # the last has changed when the check is made, so the first two are
      # looked at and found unchanged.
      let p = TmpDir / "proj"
      for d in ["gen", "src", "out"]:
        createDir(p / d)
      proc run(value: string): BuildRunResult =
        writeFile(p / "base.in", value)
        build(p, @[
          copyAction(p, "generate", p / "gen" / "x.in", "gen/x.h", policy,
            @["prepare"]),
          copyAction(p, "use", p & "/src/../gen/x.h", "out/use.txt", policy,
            @["generate"]),
          copyAction(p, "prepare", p / "base.in", "gen/x.in", policy)])
      discard run("1\n")
      check not run("1\n").launched("use")
      check run("two\n").launched("use")
      check readFile(p / "out" / "use.txt") == "two\n"

    when not defined(windows):   # making a link needs a privilege there
      for portable in [false, true]:
        test "read before it is written and again after, " & $policy &
            (if portable: ", portable identity on" else: ", portable identity off"):
          # The build itself looks at the file for the first reader. (By way
          # of a link: the engine takes a declared `src/../gen/x.h` for
          # `gen/x.h` and would order the first reader after the writer.)
          let p = TmpDir / "proj"
          for d in ["gen", "out"]:
            createDir(p / d)
          createSymlink("gen", p / "inc")
          writeFile(p / "gen" / "x.h", "0\n")
          proc run(value: string) =
            writeFile(p / "gen.in", value)
            discard build(p, @[
              copyAction(p, "before", p & "/inc/x.h", "out/before.txt",
                policy),
              copyAction(p, "write", p / "gen.in", "gen/x.h", policy,
                @["before"]),
              copyAction(p, "after", p & "/inc/x.h", "out/after.txt",
                policy, @["write"])], portable)
            check readFile(p / "gen" / "x.h") == value
            check readFile(p / "out" / "after.txt") == value
          for value in ["1\n", "1\n", "two\n", "two\n", "1\n"]:
            run(value)

    when not defined(windows):
      test "a link with a name of its own, " & $policy:
        # The link itself does not change. What it leads to becomes
        # executable, which is part of what a reader was judged by.
        let p = TmpDir / "proj"
        for d in ["gen", "include", "out"]:
          createDir(p / d)
        createSymlink("../gen/x.sh", p / "include" / "tool")
        proc run(value: string; executable: bool): BuildRunResult =
          writeFile(p / "gen.in", value)
          setFilePermissions(p / "gen.in", {fpUserRead, fpUserWrite} +
            (if executable: {fpUserExec} else: {}))
          build(p, @[
            copyAction(p, "use", p / "include" / "tool", "out/tool", policy,
              @["generate"]),
            copyAction(p, "generate", p / "gen.in", "gen/x.sh", policy)])
        discard run("1\n", false)
        check not run("1\n", false).launched("use")
        let changed = run("two\n", true)
        check fpUserExec in getFilePermissions(p / "gen" / "x.sh")
        check changed.launched("use")

  when not defined(windows):
    # The reader's own name for the file stays the same and is the plain one.
    # What a step replaces is a part of the way to it.
    const move =
      "rm -rf gen tmp && mkdir tmp && cp gen.in tmp/x.h && mv tmp gen"
    for (what, dir, readBy, command) in [
        ("a directory moved into place", "gen", "gen", move),
        ("a directory moved into place, read through a link", "gen", "alias",
          move),
        ("a link pointed elsewhere", "cur", "cur",
          "ln -sfn \"$(cat gen.in)\" cur")]:
      for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
        for readerFirst in [false, true]:
          test what & ", " & $policy & (if readerFirst:
              ", the reader listed first" else: ", the reader listed last"):
            let p = TmpDir / "proj"
            for d in ["v1", "v2", "out"]:
              createDir(p / d)
            createSymlink("gen", p / "between")
            createSymlink("between", p / "alias")
            writeFile(p / "v1" / "x.h", "one")
            writeFile(p / "v2" / "x.h", "the second")
            proc run(value: string): BuildRunResult =
              if readFileOr(p / "gen.in") != value:
                writeFile(p / "gen.in", value)
              var replace = action("replace",
                [findExe("sh"), "-e", "-c", command &
                  " && touch done && printf 'done: gen.in\\n' > replace.d"],
                cwd = p, inputs = [p / "gen.in"],
                outputs = [p / dir],
                cacheable = true, depfile = "replace.d",
                governingLockIdentity = lockIdentityOutsideSolvedGraph())
              replace.actionCachePolicy = policy
              let use = copyAction(p, "use", p / readBy / "x.h", "out/use.txt",
                policy, @["replace"])
              build(p, if readerFirst: @[use, replace] else: @[replace, use])
            discard run("v1")
            check not run("v1").launched("use")
            let changed = run("v2")
            check changed.launched("use")
            check readFile(p / "out" / "use.txt") ==
              readFile(p / dir / "x.h")

    for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
      for optional in [false, true]:
        test "read before a directory is replaced and again after, " &
            $policy & (if optional: ", an optional output" else: ""):
          # With an optional output the check before the build is not made:
          # here the build itself looks at the file for the first reader.
          let p = TmpDir / "proj"
          for d in ["gen", "out"]:
            createDir(p / d)
          createSymlink("gen", p / "inc")
          writeFile(p / "gen" / "x.h", "0")
          proc run(value: string) =
            if readFileOr(p / "gen.in") != value:
              writeFile(p / "gen.in", value)
            var replace = action("replace", [findExe("sh"), "-e", "-c",
                move & " && touch done && printf 'done: gen.in\\n' > replace.d"],
              cwd = p, deps = ["before"], inputs = [p / "gen.in"],
              outputs = (if optional: @[p / "done"] else: @[p / "gen"]),
              optionalOutputs = (if optional: @[p / "gen"] else: @[]),
              cacheable = true, depfile = "replace.d",
              governingLockIdentity = lockIdentityOutsideSolvedGraph())
            replace.actionCachePolicy = policy
            discard build(p, @[
              copyAction(p, "before", p / "inc" / "x.h", "out/before.txt",
                policy),
              replace,
              copyAction(p, "after", p / "inc" / "x.h", "out/after.txt",
                policy, @["replace"])])
            check readFile(p / "gen" / "x.h") == value
            check readFile(p / "out" / "after.txt") == value
          for value in ["one", "one", "the second", "the second", "one"]:
            run(value)

    for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
      test "read before a directory that is only a declared write root is " &
          "replaced and again after, " & $policy:
        # The step declares a stamp as its output and the directory as a root
        # that it writes. It runs without the monitor, so nothing else tells.
        let p = TmpDir / "proj"
        for d in ["gen", "out"]:
          createDir(p / d)
        createSymlink("gen", p / "inc")
        writeFile(p / "gen" / "x.h", "0")
        proc run(value: string) =
          if readFileOr(p / "gen.in") != value:
            writeFile(p / "gen.in", value)
          var replace = action("replace", [findExe("sh"), "-e", "-c",
              move & " && cp gen.in done && printf 'done: gen.in\\n' > replace.d"],
            cwd = p, deps = ["before"], inputs = [p / "gen.in"],
            outputs = [p / "done"], cacheable = true, depfile = "replace.d",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
          replace.actionCachePolicy = policy
          replace.declaredOutputs = @[p / "gen"]
          discard build(p, @[
            copyAction(p, "before", p / "inc" / "x.h", "out/before.txt",
              policy),
            replace,
            copyAction(p, "after", p / "inc" / "x.h", "out/after.txt",
              policy, @["replace"])])
          check readFile(p / "gen" / "x.h") == value
          check readFile(p / "out" / "after.txt") == value
        for value in ["one", "one", "the second", "the second", "a third one"]:
          run(value)

    for policy in [ffpChecksum, ffpHybrid, ffpTimestamp]:
      test "read before its directory is renamed away and looked for again, " &
          $policy:
        let p = TmpDir / "proj"
        for d in ["gen", "out"]:
          createDir(p / d)
        writeFile(p / "gen" / "x.h", "content")
        # The monitor names the source of a rename as a read of it.
        writeReport(p / "move.report", p / "gen", "rename source run=1-4242-1")
        writeReport(p / "look.report", p / "gen" / "x.h", "")
        proc run(what: string) =
          writeFile(p / "what.in", what)
          var move = action("move", [findExe("sh"), "-e", "-c",
              "case $(cat what.in) in move) mv gen old;; esac; " &
              "cp what.in done; cp move.report move.iomon"],
            cwd = p, deps = ["before"], inputs = [p / "what.in"],
            outputs = [p / "done"], cacheable = true,
            dependencyPolicy = reportPolicy(p / "move.iomon"),
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
          move.actionCachePolicy = policy
          var look = action("look", [findExe("sh"), "-e", "-c",
              "if [ -e gen/x.h ]; then cp gen/x.h out/look.txt; " &
              "else printf none > out/look.txt; fi; " &
              "cp look.report look.iomon"],
            cwd = p, deps = ["move"], outputs = [p / "out" / "look.txt"],
            cacheable = true, dependencyPolicy = reportPolicy(p / "look.iomon"),
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
          look.actionCachePolicy = policy
          discard build(p, @[
            copyAction(p, "before", p / "gen" / "x.h", "out/before.txt",
              policy), move, look])
        run("stay")
        check readFile(p / "out" / "look.txt") == "content"
        run("move")
        check not dirExists(p / "gen")
        check readFile(p / "out" / "look.txt") == "none"
