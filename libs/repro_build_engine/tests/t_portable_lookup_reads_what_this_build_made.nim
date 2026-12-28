## The portable lookup identifies an action's input as this build made it,
## never as an older record or an older file on disk states it
## (Edge-Derived-Identities.md section 3.5: no false accept).
##
## * A file inside a produced directory that a LATER action rewrites or adds
##   is that later action's output, not the directory's record's.
## * Where several actions write to one place, the last of them decides, and
##   their stored outputs are put back in the order they were written.
## * A generated file read through another spelling of its path, or through a
##   link, is still the generated file.
##
## Each case also runs with the portable identity off, where the ordinary
## lookup decides: the same graph must end with the same bytes.
##
## MOCK POLICY: NO MOCKS. The real `runBuild`, the real local memo plane and
## output store, builtin actions over real files.

import std/[options, os, sequtils, strutils, tables, unittest]

import repro_build_engine
import repro_hash
import repro_local_store
import io_mon/[capabilities, types, writer]
import repro_test_support/reasoned_skip

let TmpDir = absolutePath("build/test-tmp/t_portable_lookup_reads_what_this_build_made-" &
  $getCurrentProcessId())

# The shell of the steps a fragment creates, in a root of its own.
let Shell = when defined(windows): "" else: expandFilename("/bin/sh")

proc weak(id: string): ContentDigest =
  casDigest(id.toOpenArrayByte(0, id.high), domain = hdActionFingerprint)

proc writeAction(project, id, output, text, input: string): BuildAction =
  BuildAction(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText, id: id, inputs: @[input],
    outputs: @[project / output], cwd: project, cacheable: true,
    actionCachePolicy: ffpChecksum, weakFingerprint: weak(id),
    builtinText: text)

proc treeAction(p: string; id = "tree"; deps: seq[string] = @[];
                entries = @["cfg.txt"]): BuildAction =
  ## Makes the directory `<id>/` from `entries` of `pkg/`.
  var inputs: seq[string] = @[]
  for entry in entries:
    if not entry.startsWith("symlink"):
      inputs.add(p / "pkg" / entry)
  BuildAction(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakPreserveTree, id: id, deps: deps,
    inputs: inputs,
    outputs: @[p / ".repro" / "preserve-tree" / (id & ".manifest")],
    declaredOutputs: @[p / id], cwd: p, cacheable: true,
    actionCachePolicy: ffpChecksum, weakFingerprint: weak(id & "\n" & entries.join("\n")),
    builtinText: "pkg\n" & id, builtinEntries: entries)

proc copyAction(project, id, input, output: string;
                deps: seq[string] = @[]): BuildAction =
  ## An action whose definition never changes while its output follows its
  ## input, as a compile's does.
  BuildAction(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakCopyFile, id: id, deps: deps, inputs: @[input],
    outputs: @[project / output], cwd: project, cacheable: true,
    actionCachePolicy: ffpChecksum, weakFingerprint: weak(id))

proc observing(action: BuildAction; path, capture: string;
               listing = true): BuildAction =
  ## `action`, observed to list `path` (or to probe it): the capture is one
  ## the monitor would write, encoded by its own writer.
  let raw = encodeCanonical(profileRecords(defaultHooksMonitorProfile()) &
    @[MonitorRecord(
      kind: if listing: mrDirectoryEnumerate else: mrPathProbe,
      observationKind: if listing: moDirectoryEnumerate else: moPathProbe,
      osPid: 4242, threadId: 4242, path: path)])
  var text = newString(raw.len)
  copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(capture, text)
  result = action
  result.monitorDepfile = capture

proc keepFiles(project: string; kept: var Table[string, string]) =
  for path in walkDirRec(project):
    kept[fileContentHex(path)] = readFile(path)

proc restorerOf(kept: Table[string, string]; lost: string):
    PortableMemoRestorer =
  ## Puts outputs back from the bytes in `kept`, a directory as a whole, as
  ## the binary cache's transport does. Those of `lost` it does not have.
  result = proc (roots: seq[LogicalRoot]; record: PortableMemoRecord):
      string {.gcsafe.} =
    {.cast(gcsafe).}:
      for output in record.outputs:
        if output.path.endsWith(lost):
          return "no bytes for " & output.path
      for output in record.outputs:
        let place = toPhysicalPath(roots, output.path).get()
        if output.directory:
          removeDir(place)
          createDir(place)
          for entry in output.entries:
            createDir((place / entry.rel).parentDir)
            case entry.kind
            of tekDirectory: createDir(place / entry.rel)
            of tekFile: writeFile(place / entry.rel, kept[entry.identity])
            of tekLinkToFile, tekLinkToDir:
              createSymlink(entry.identity, place / entry.rel)
        else:
          createDir(place.parentDir)
          writeFile(place, kept[output.digest])
    ""

proc build(project: string; actions: seq[BuildAction]; lookup: bool;
           restorer: PortableMemoRestorer = nil; shared = ""):
    BuildRunResult =
  var config = defaultBuildEngineConfig(project.parentDir / "cache")
  if shared.len > 0:
    config.actionCacheRoot = shared
  config.portableMemoRestorer = restorer
  config.maxParallelism = 1
  config.bypassRunQuota = true
  # As `repro` sets it up: with REPRO_PORTABLE_CACHE=0 there is no portable
  # identity at all, and the ordinary lookup may reuse outputs in place.
  config.rebuildMissingOutputsOnCacheHit = true
  config.filesystemRoots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked),
    LogicalRoot(label: "work", path: project / "build", kind: lrkTracked)]
  if Shell.len > 0:
    config.filesystemRoots.add(LogicalRoot(label: "tools",
      path: Shell.parentDir, kind: lrkTracked))
  if lookup:
    config.portableRoots = config.filesystemRoots
    config.portableLookup = true
  result = runBuild(graph(actions, newSeq[BuildPool]()), config)
  for r in result.results:
    checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched & " " &
      r.reason & " portable=" & $r.portable & " " & r.portableReason &
      " " & r.stderr)
  for event in result.trace:
    checkpoint($event)
  # Raised, not required: `require` would end the program, and with it every
  # case after this one.
  for r in result.results:
    if r.status notin {asSucceeded, asCacheHit, asUpToDate}:
      raise newException(ValueError, r.id & " is " & $r.status)

proc resultOf(run: BuildRunResult; id: string): ActionResult =
  for r in run.results:
    if r.id == id:
      return r
  raise newException(KeyError, "no result for " & id)

proc resolved(run: BuildRunResult; id: string): bool =
  ## Whether the portable lookup, not the ordinary one, found a record.
  for event in run.trace:
    if event.actionId == id and event.event == "portable-resolved":
      return true

proc switched(p: string; lookup: bool;
              actionsOf: proc (second: bool): seq[BuildAction]) =
  ## Build one state, then another, and each of them again. "use" must be
  ## matched against the state that is built, in the lookup before the build
  ## as in the one made during it.
  var kept = initTable[string, string]()
  proc run(second: bool; launches = false): string =
    let run = build(p, actionsOf(second), lookup, restorerOf(kept, "\x00"))
    keepFiles(p, kept)
    if launches:
      check run.resultOf("use").launched
    elif lookup:
      # Found again by its record, if need be by a second lookup once what
      # it reads is in place.
      check run.resolved("use")
    run.resultOf("use").portableStrongHex
  let one = run(false, launches = true)
  let two = run(true, launches = true)
  if lookup:
    require one.len > 0
    check two != one
    check run(false) == one
    check run(true) == two

suite "the portable lookup reads what this build made":

  setup:
    if dirExists(TmpDir):
      removeDir(TmpDir)
    createDir(TmpDir)

  for lookup in [false, true]:
    let how = if lookup: "portable lookup on" else: "portable identity off"

    test "a file a later action rewrites in a produced directory: " & how:
      let p = TmpDir / "rewrite" / "proj"
      createDir(p / "pkg")
      createDir(p / "out")
      writeFile(p / "pkg" / "cfg.txt", "A\n")
      proc run(m: string): BuildRunResult =
        writeFile(p / "m.txt", m)
        build(p, @[
          treeAction(p),
          copyAction(p, "rewrite", p / "m.txt", "tree/cfg.txt", @["tree"]),
          copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
            @["tree", "rewrite"])], lookup)
      let first = run("A\n")
      require first.resultOf("use").launched
      let second = run("B\n")
      check second.resultOf("rewrite").launched
      check second.resultOf("use").launched
      check readFile(p / "tree" / "cfg.txt") == "B\n"
      check readFile(p / "out" / "use.txt") == "B\n"

    test "a file a later action adds to a produced directory: " & how:
      let p = TmpDir / "add" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      writeFile(p / "pkg" / "cfg.txt", "A\n")
      writeFile(p / "m.txt", "M\n")
      proc run(adding: bool): BuildRunResult =
        var actions = @[treeAction(p)]
        var deps = @["tree"]
        if adding:
          actions.add(copyAction(p, "add", p / "m.txt", "tree/extra.txt",
            @["tree"]))
          deps.add("add")
        actions.add(copyAction(p, "use", p / "tree" / "cfg.txt",
          "out/use.txt", deps).observing(p / "tree", p.parentDir / "use.rdep"))
        build(p, actions, lookup)
      let without = run(false)
      require without.resultOf("use").launched
      # The listing has a name more, whatever the record of "tree" says.
      let added = run(true)
      check added.resultOf("use").launched
      # With everything up to date it is still the record of THAT listing.
      let again = run(true)
      check not again.resultOf("use").launched
      if lookup:
        check added.resultOf("use").portableStrongHex !=
          without.resultOf("use").portableStrongHex
        check again.resultOf("use").portableStrongHex ==
          added.resultOf("use").portableStrongHex

    test "a directory a later action makes over an earlier one's file: " & how:
      let p = TmpDir / "over" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      writeFile(p / "pkg" / "cfg.txt", "from the directory\n")
      writeFile(p / "m.txt", "from the first\n")
      proc run(over: bool): BuildRunResult =
        var actions = @[copyAction(p, "first", p / "m.txt", "tree/cfg.txt")]
        var deps = @["first"]
        if over:
          actions.add(treeAction(p, deps = @["first"]))
          deps.add("tree")
        actions.add(copyAction(p, "use", p / "tree" / "cfg.txt",
          "out/use.txt", deps))
        build(p, actions, lookup)
      discard run(false)
      check readFile(p / "out" / "use.txt") == "from the first\n"
      discard run(true)
      check readFile(p / "out" / "use.txt") == "from the directory\n"

    test "a directory is put back before what a later action wrote in it: " &
        how:
      let p = TmpDir / "order" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      writeFile(p / "pkg" / "cfg.txt", "A\n")
      var kept = initTable[string, string]()
      proc run(m: string; restorer: PortableMemoRestorer = nil):
          BuildRunResult =
        writeFile(p / "m.txt", m)
        var rewrite = copyAction(p, "rewrite", p / "m.txt", "tree/cfg.txt",
          @["tree"])
        rewrite.targetNames = @["rewritten"]
        result = build(p, @[treeAction(p), rewrite,
          copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
            @["rewrite"]),
          copyAction(p, "last", p / "pkg" / "cfg.txt", "out/last.txt",
            @["tree", "rewrite"])], lookup, restorer)
        keepFiles(p, kept)
      discard run("A\n")
      discard run("B\n")
      # Nothing of "tree" is left, its manifest included, so nothing asks for
      # it. "last" cannot be put back, which makes the pre-pass start over and
      # need "tree", when the file "rewrite" made in there is in place again.
      for d in ["tree", ".repro"]:
        removeDir(p / d)
      removeFile(p / "out" / "last.txt")
      let again = run("B\n", restorerOf(kept, "last.txt"))
      if lookup:
        check again.resolved("rewrite")
        check again.trace.anyIt(it.actionId == "last" and
          it.event == "portable-restore-failed")
      check readFile(p / "tree" / "cfg.txt") == "B\n"
      check readFile(p / "out" / "use.txt") == "B\n"

    test "a directory and a file in it whose steps have no order: " & how:
      let p = TmpDir / "noorder" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      writeFile(p / "pkg" / "cfg.txt", "A\n")
      writeFile(p / "m.txt", "M\n")
      var kept = initTable[string, string]()
      proc run(adding = true): BuildRunResult =
        var actions = @[treeAction(p)]
        var deps = @["tree"]
        if adding:
          actions.add(copyAction(p, "add", p / "m.txt", "tree/extra.txt"))
          deps.add("add")
        # Reads the added file by its name, and lists the directory.
        actions.add(copyAction(p, "use",
          p / (if adding: "tree/extra.txt" else: "tree/cfg.txt"),
          "out/use.txt", deps).observing(p / "tree", p.parentDir / "use.rdep"))
        result = build(p, actions, lookup, restorerOf(kept, "\x00"))
        keepFiles(p, kept)
      check run().resultOf("use").launched
      # Nothing changed: the directory must not be put back over the file.
      let again = run()
      check readFile(p / "tree" / "extra.txt") == "M\n"
      check readFile(p / "tree" / "cfg.txt") == "A\n"
      check readFile(p / "out" / "use.txt") == "M\n"
      check not again.resultOf("use").launched

    test "a directory without, then with, another step's file: " & how:
      let p = TmpDir / "noorder2" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      for f in ["pkg/cfg.txt", "m.txt", "c.in"]:
        writeFile(p / f, f)
      var kept = initTable[string, string]()
      proc run(adding: bool): BuildRunResult =
        var actions = @[treeAction(p)]
        var deps = @["tree"]
        if adding:
          actions.add(copyAction(p, "add", p / "m.txt", "tree/extra.txt"))
          deps.add("add")
        actions.add(copyAction(p, "use", p / "c.in", "out/use.txt", deps)
          .observing(p / "tree", p.parentDir / "use.rdep"))
        result = build(p, actions, lookup, restorerOf(kept, "\x00"))
        keepFiles(p, kept)
      let without = run(false)
      let added = run(true)
      check added.resultOf("use").launched
      # The listing has the added file, not the one of the first build.
      let again = run(true)
      check fileExists(p / "tree" / "extra.txt")
      if lookup:
        check added.resultOf("use").portableStrongHex !=
          without.resultOf("use").portableStrongHex
        check again.resultOf("use").portableStrongHex ==
          added.resultOf("use").portableStrongHex
        # Neither may have been recorded with the other's file: a build
        # without "add" is the first one again.
        for d in ["tree", "out", ".repro"]:
          removeDir(p / d)
        createDir(p / "out")
        let back = run(false)
        check not fileExists(p / "tree" / "extra.txt")
        check back.resultOf("use").portableStrongHex ==
          without.resultOf("use").portableStrongHex

    test "a later step's file is not recorded as the directory's: " & how:
      # The directory's bytes are not to be had, so the ordinary lookup finds
      # it in place, with the file "add" left there in the build before.
      let p = TmpDir / "later-file" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      for f in ["pkg/cfg.txt", "m.txt", "c.in"]:
        writeFile(p / f, f)
      proc run(adding: bool): BuildRunResult =
        var actions = @[treeAction(p)]
        var deps = @["tree"]
        if adding:
          actions.add(copyAction(p, "add", p / "m.txt", "tree/extra.txt",
            @["tree"]))
          deps.add("add")
        actions.add(copyAction(p, "use", p / "c.in", "out/use.txt", deps)
          .observing(p / "tree", p.parentDir / "use.rdep"))
        build(p, actions, lookup)
      let without = run(false)
      discard run(true)
      discard run(true)
      for d in ["tree", "out", ".repro"]:
        removeDir(p / d)
      createDir(p / "out")
      let back = run(false)
      check not fileExists(p / "tree" / "extra.txt")
      if lookup:
        check back.resultOf("use").portableStrongHex ==
          without.resultOf("use").portableStrongHex

    for ordered in [false, true]:
      test "a directory is not put back over the file of a step that ran (" &
          (if ordered: "listed after it" else: "listed before it") & "): " &
          how:
        # The step that makes the directory does not empty it first.
        if Shell.len == 0:
          skip("no POSIX shell on Windows; the steps here are shell scripts")
        else:
          let p = TmpDir / "wipe" / "proj"
          for d in ["pkg", "out", "tree"]:
            createDir(p / d)
          writeFile(p / "m.txt", "M\n")
          writeFile(p / "pkg" / "cfg.txt", "A\n")
          var kept = initTable[string, string]()
          proc run(adding: bool): BuildRunResult =
            let tree = action("tree", [Shell, "-c",
                "mkdir -p tree && read x < pkg/cfg.txt; echo $x > tree/cfg.txt; " &
                "echo 'tree: pkg/cfg.txt' > out/tree.d"],
              cwd = p, depfile = p / "out" / "tree.d",
              inputs = [p / "pkg" / "cfg.txt"], outputs = [p / "tree"],
              cacheable = true, actionCachePolicy = ffpChecksum,
              weakFingerprint = weak("tree-process"),
              env = ["PATH=" & getEnv("PATH")],
              governingLockIdentity = lockIdentityOutsideSolvedGraph())
            let add = copyAction(p, "add", p / "m.txt", "tree/extra.txt")
            var actions =
              if not adding: @[tree]
              elif ordered: @[tree, add]
              else: @[add, tree]
            var use = copyAction(p, "use",
              p / (if adding: "tree/extra.txt" else: "tree/cfg.txt"),
              "out/use.txt", if adding: @["tree", "add"] else: @["tree"])
            use.weakFingerprint = weak("use " & $adding)
            actions.add(use)
            result = build(p, actions, lookup, restorerOf(kept, "\x00"))
            keepFiles(p, kept)
          discard run(false)
          for turn in 1 .. 3:
            discard run(true)
            check readFile(p / "tree" / "extra.txt") == "M\n"
            check readFile(p / "tree" / "cfg.txt") == "A\n"
            check readFile(p / "out" / "use.txt") == "M\n"

    test "what a later step added is there when the pre-pass starts over: " &
        how:
      let p = TmpDir / "again" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      writeFile(p / "pkg" / "cfg.txt", "A\n")
      writeFile(p / "m.txt", "M\n")
      var kept = initTable[string, string]()
      proc run(lost: string): BuildRunResult =
        var tree = treeAction(p)
        tree.targetNames = @["tree"]
        result = build(p, @[tree,
          copyAction(p, "later", p / "m.txt", "tree/extra.txt", @["tree"]),
          copyAction(p, "use", p / "tree" / "extra.txt", "out/use.txt",
            @["later"]),
          copyAction(p, "last", p / "pkg" / "cfg.txt", "out/last.txt",
            @["tree"])], lookup, restorerOf(kept, lost))
        keepFiles(p, kept)
      discard run("\x00")
      # The ordinary lookup does not put back a declared write root.
      for d in (if lookup: @["tree", "out", ".repro"] else: @["out"]):
        removeDir(p / d)
      createDir(p / "out")
      let again = run("last.txt")
      if lookup:
        check again.resolved("later")
        check again.trace.anyIt(it.actionId == "last" and
          it.event == "portable-restore-failed")
      check readFile(p / "tree" / "cfg.txt") == "A\n"
      check readFile(p / "tree" / "extra.txt") == "M\n"

    for adds in [false, true]:
      let what = if adds: "adds a file" else: "rewrites a file"
      test "a directory is put back with what a later step that " & what &
          " left in it: " & how:
        let p = TmpDir / "whole" / "proj"
        for d in ["pkg", "out"]:
          createDir(p / d)
        writeFile(p / "pkg" / "cfg.txt", "A\n")
        writeFile(p / "m.txt", "B\n")
        let written = if adds: "tree/extra.txt" else: "tree/cfg.txt"
        var kept = initTable[string, string]()
        proc run(): BuildRunResult =
          # A result of the build by its name; the step after it is not.
          var tree = treeAction(p)
          tree.targetNames = @["tree"]
          result = build(p, @[tree,
            copyAction(p, "later", p / "m.txt", written, @["tree"]),
            copyAction(p, "use", p / written, "out/use.txt", @["later"])],
            lookup, restorerOf(kept, "\x00"))
          keepFiles(p, kept)
        discard run()
        check readFile(p / written) == "B\n"
        for d in ["tree", ".repro", "out"]:   # as in a fresh checkout
          removeDir(p / d)
        createDir(p / "out")
        let again = run()
        if lookup:
          check again.resolved("tree")
          check again.resolved("later")
          check again.resolved("use")
        # With the identity off nothing puts the rest of the directory back:
        # the ordinary record of "tree" holds its manifest only.
        if lookup or not adds:
          check readFile(p / "tree" / "cfg.txt") ==
            (if adds: "A\n" else: "B\n")
        check fileExists(p / written) and readFile(p / written) == "B\n"
        check readFile(p / "out" / "use.txt") == "B\n"

    when not defined(windows):   # `..` is folded there, by the system too
      for (what, asFile, kept) in [("is gone", false, true),
                                   ("is gone, in a fresh checkout", false, false),
                                   ("became a file", true, true)]:
        test "a parent walk through a directory that " & what & ": " & how:
          let p = TmpDir / "gap" / "proj"
          for d in ["src/arch", "out"]:
            createDir(p / d)
          for f in ["c.in", "gen.in"]:
            writeFile(p / f, f)
          proc run(): BuildRunResult =
            build(p, @[
              writeAction(p, "generate", "gen/x.h", "1\n", p / "gen.in"),
              copyAction(p, "use", p / "c.in", "out/use.txt", @["generate"])
                .observing(p & "/src/arch/../../gen/x.h",
                  p.parentDir / "use.rdep", listing = false)], lookup)
          let found = run()
          check found.resultOf("use").launched
          removeDir(p / "src" / "arch")
          if asFile:
            writeFile(p / "src" / "arch", "")
          if not kept:
            removeDir(p / "gen")
          # The system finds nothing under that name now.
          let lost = run()
          check lost.resultOf("use").launched
          if lookup:
            check lost.resultOf("use").portableStrongHex !=
              found.resultOf("use").portableStrongHex

    test "a file beside a produced directory, looked for through it: " & how:
      let p = TmpDir / "beside" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      writeFile(p / "pkg" / "cfg.txt", "A\n")
      proc run(): BuildRunResult =
        build(p, @[treeAction(p),
          copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
            @["tree"]).observing(p & "/tree/../late.txt",
              p.parentDir / "use.rdep", listing = false)], lookup)
      require run().resultOf("use").launched
      check not run().resultOf("use").launched
      writeFile(p / "late.txt", "here now\n")
      check run().resultOf("use").launched

    test "a directory only a later action makes in a produced one" & ": " & how:
      let p = TmpDir / "inner" / "proj"
      for d in ["pkg", "out"]:
        createDir(p / d)
      writeFile(p / "pkg" / "cfg.txt", "A\n")
      writeFile(p / "m.txt", "M\n")
      switched(p, lookup, proc (second: bool): seq[BuildAction] =
        result = @[treeAction(p)]
        var deps = @["tree"]
        if second:
          result.add(copyAction(p, "add", p / "m.txt", "tree/sub/x.txt",
            @["tree"]))
          deps.add("add")
        result.add(copyAction(p, "use", p / "tree" / "cfg.txt",
          "out/use.txt", deps).observing(p / "tree" / "sub",
            p.parentDir / "use.rdep", listing = false)))

    for (name, spelling) in [("..", "/tree/sub/../x.h"),
                             (".", "/tree/./x.h"), ("//", "/tree//x.h")]:
      test "a produced file looked for with" & " " & name & " in its path: " & how:
        let p = TmpDir / "spelled" / "proj"
        for d in ["pkg/sub", "out"]:
          createDir(p / d)
        for f in ["cfg.txt", "x.h", "sub/keep.txt"]:
          writeFile(p / "pkg" / f, f)
        switched(p, lookup, proc (second: bool): seq[BuildAction] =
          var entries = @["cfg.txt", "sub/keep.txt"]
          if second:
            entries.add("x.h")
          @[treeAction(p, entries = entries),
            copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
              @["tree"]).observing(p & spelling, p.parentDir / "use.rdep",
                listing = false)])

    when not defined(windows):
      test "a produced file looked for through a produced link" & ": " & how:
        let p = TmpDir / "versions" / "proj"
        for d in ["pkg/v1", "out"]:
          createDir(p / d)
        for f in ["cfg.txt", "v1/keep.h", "v1/opt.h"]:
          writeFile(p / "pkg" / f, f)
        createSymlink("v1", p / "pkg" / "current")
        switched(p, lookup, proc (second: bool): seq[BuildAction] =
          var entries = @["cfg.txt", "v1/keep.h", "symlink\tcurrent\tv1"]
          if second:
            entries.add("v1/opt.h")
          @[treeAction(p, entries = entries),
            copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
              @["tree"]).observing(p / "tree/current/opt.h",
                p.parentDir / "use.rdep", listing = false)])

      test "a produced file whose mode a later action changes: " & how:
        let p = TmpDir / "mode" / "proj"
        for d in ["pkg", "out"]:
          createDir(p / d)
        for f in ["pkg/cfg.txt", "pkg/run.sh", "m.sh"]:
          writeFile(p / f, "same\n")
        proc run(executable: bool): BuildRunResult =
          setFilePermissions(p / "m.sh", {fpUserRead, fpUserWrite} +
            (if executable: {fpUserExec} else: {}))
          build(p, @[treeAction(p, entries = @["cfg.txt", "run.sh"]),
            copyAction(p, "chmod", p / "m.sh", "tree/run.sh", @["tree"]),
            copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
              @["tree", "chmod"]).observing(p / "tree" / "run.sh",
                p.parentDir / "use.rdep", listing = false)], lookup)
        let plain = run(false)
        let changed = run(true)
        check changed.resultOf("use").launched
        require fpUserExec in getFilePermissions(p / "tree" / "run.sh")
        if lookup:
          check changed.resultOf("use").portableStrongHex !=
            plain.resultOf("use").portableStrongHex

      test "a file a later action no longer adds to a produced directory: " & how:
        let p = TmpDir / "removed" / "proj"
        for d in ["pkg", "out"]:
          createDir(p / d)
        writeFile(p / "pkg" / "cfg.txt", "A\n")
        proc run(): BuildRunResult =
          var add = action("add", ["/bin/sh", "-c",
              "[ -e without.on ] || echo opt > tree/opt.txt"], cwd = p,
            deps = ["tree"], cacheable = false,
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
          # The engine removes an optional output before the action runs.
          add.optionalOutputs = @[p / "tree" / "opt.txt"]
          build(p, @[treeAction(p, entries = @["cfg.txt"]), add,
            copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
              @["tree", "add"]).observing(p / "tree" / "opt.txt",
                p.parentDir / "use.rdep", listing = false)], lookup)
        let there = run()
        require fileExists(p / "tree" / "opt.txt")
        writeFile(p / "without.on", "")
        let without = run()
        check without.resultOf("use").launched
        require not fileExists(p / "tree" / "opt.txt")
        if lookup:
          check without.resultOf("use").portableStrongHex !=
            there.resultOf("use").portableStrongHex

    for (name, dir, spelling) in [
        ("a parent walk", "gen", "/src/../gen/opt.h"),
        ("a parent walk into a root inside the project", "build/gen",
          "/src/../build/gen/opt.h"),
        ("a link to nothing yet", "gen", "/include/opt.h")]:
      when defined(windows):
        if "link" in name:
          continue
      test "a generated file not there yet, looked for through " & name &
          ": " & how:
        let p = TmpDir / "later" / "proj"
        for d in ["src", "include", "out"]:
          createDir(p / d)
        when not defined(windows):
          createSymlink("../gen/opt.h", p / "include" / "opt.h")
        for f in ["c.in", "gen.in"]:
          writeFile(p / f, f)
        proc run(generated: bool): BuildRunResult =
          var actions: seq[BuildAction] = @[]
          var deps: seq[string] = @[]
          if generated:
            actions.add(writeAction(p, "generate", dir & "/opt.h", "1\n",
              p / "gen.in"))
            deps.add("generate")
          actions.add(copyAction(p, "use", p / "c.in", "out/use.txt", deps)
            .observing(p & spelling, p.parentDir / "use.rdep",
              listing = false))
          build(p, actions, lookup)
        let without = run(false)
        let generated = run(true)
        check generated.resultOf("use").launched
        removeDir(p / dir)   # as in a fresh checkout with the same cache
        let again = run(true)
        if lookup:
          check generated.resultOf("use").portableStrongHex !=
            without.resultOf("use").portableStrongHex
          check again.resultOf("use").portableStrongHex ==
            generated.resultOf("use").portableStrongHex

    # Links are not followed on Windows, and making one needs a privilege.
    const spellings =
      when defined(windows): @[("a parent walk", "/src/../gen/x.h", false)]
      else: @[
        ("a parent walk", "/src/../gen/x.h", false),
        ("a link", "/include/x.h", false),
        ("a linked directory", "/inc/x.h", false),
        ("a parent walk in a project behind a link", "/src/../gen/x.h", true)]

    for (name, header, linkedRoot) in spellings:

      test "a generated file read through " & name & ": " & how:
        let real = TmpDir / "spelling" / "proj"
        for d in ["gen", "src", "include", "out"]:
          createDir(real / d)
        when not defined(windows):
          createSymlink("../gen/x.h", real / "include" / "x.h")
          createSymlink("gen", real / "inc")
        var p = real
        if linkedRoot:
          createSymlink(TmpDir / "spelling", TmpDir / "alias")
          p = TmpDir / "alias" / "proj"
        proc run(text: string): BuildRunResult =
          writeFile(p / "gen.in", text)
          build(p, @[
            writeAction(p, "generate", "gen/x.h", text, p / "gen.in"),
            copyAction(p, "compile", p & header, "out/main.o",
              @["generate"])], lookup)
        discard run("1\n")
        discard run("2\n")
        check readFile(p / "out" / "main.o") == "2\n"
        # Back to the first input, as after a branch switch.
        let back = run("1\n")
        check readFile(p / "gen" / "x.h") == "1\n"
        check readFile(p / "out" / "main.o") == "1\n"
        # Both results are known, so neither action has to run.
        check not back.resultOf("generate").launched
        check not back.resultOf("compile").launched
        if lookup:
          # By its portable record, not only by the ordinary one after a miss.
          check back.resolved("compile")

    when not defined(windows):
      test "a directory of outputs listed through links: " & how:
        let real = TmpDir / "listing" / "proj"
        for d in ["gen", "out"]:
          createDir(real / d)
        createSymlink("gen", real / "inc")
        createSymlink(TmpDir / "listing", TmpDir / "alias")
        let p = TmpDir / "alias" / "proj"
        for f in ["a.in", "b.in", "c.in"]:
          writeFile(p / f, f)
        proc run(both: bool): BuildRunResult =
          var actions = @[writeAction(p, "a", "gen/a", "a\n", p / "a.in")]
          var deps = @["a"]
          if both:
            actions.add(writeAction(p, "b", "gen/b", "b\n", p / "b.in"))
            deps.add("b")
          actions.add(copyAction(p, "use", p / "c.in", "out/use.txt", deps)
            .observing(p / "inc", p.parentDir / "use.rdep"))
          build(p, actions, lookup)
        let two = run(true)
        removeFile(p / "gen" / "b")
        let one = run(false)
        check one.resultOf("use").launched
        let again = run(true)
        if lookup:
          check one.resultOf("use").portableStrongHex !=
            two.resultOf("use").portableStrongHex
          check again.resultOf("use").portableStrongHex ==
            two.resultOf("use").portableStrongHex

  test "a directory of generated files, listed by its own name, is shared":
    # In a fresh checkout nothing is there yet: the records of the steps say
    # what will be.
    let p = TmpDir / "above" / "proj"
    for d in ["gen", "out"]:
      createDir(p / d)
    for f in ["a.in", "b.in", "c.in"]:
      writeFile(p / f, f)
    proc run(): BuildRunResult =
      build(p, @[writeAction(p, "a", "gen/a", "a\n", p / "a.in"),
        writeAction(p, "b", "gen/b", "b\n", p / "b.in"),
        copyAction(p, "use", p / "c.in", "out/use.txt", @["a", "b"])
          .observing(p / "gen", p.parentDir / "use.rdep")], true)
    check run().resultOf("use").launched
    removeDir(p / "gen")
    let again = run()
    check again.resolved("use")
    check not again.resultOf("use").launched

  test "a reader of a generated file under another name is still shared":
    let shared = TmpDir / "shared"
    proc run(name: string): BuildRunResult =
      let p = TmpDir / name / "proj"
      for d in ["gen", "src", "out"]:
        createDir(p / d)
      writeFile(p / "gen.in", "1\n")
      var compile = writeAction(p, "compile", "out/main.o", "object\n",
        p & "/src/../gen/x.h")
      compile.deps = @["generate"]
      result = build(p, @[
        writeAction(p, "generate", "gen/x.h", "1\n", p / "gen.in"), compile],
        true, shared = shared)
      check readFile(p / "out" / "main.o") == "object\n"
    check run("one").resultOf("compile").launched
    # Another checkout: both come from the first one's records, and the
    # header, which nothing needs, is not even put in place.
    let second = run("two")
    check second.resolved("generate")
    check second.resolved("compile")
    check not second.resultOf("compile").launched
    check not fileExists(TmpDir / "two" / "proj" / "gen" / "x.h")

  test "a reader is shared after a step that ran wrote the same bytes":
    # "tree" is served from its record and its directory is in place; "same"
    # runs in every build. What stands there then is on disk.
    let p = TmpDir / "same" / "proj"
    for d in ["pkg", "out"]:
      createDir(p / d)
    writeFile(p / "pkg" / "cfg.txt", "A\n")
    writeFile(p / "m.txt", "A\n")
    proc run(): BuildRunResult =
      var same = copyAction(p, "same", p / "m.txt", "tree/cfg.txt", @["tree"])
      same.cacheable = false
      build(p, @[treeAction(p), same,
        copyAction(p, "use", p / "tree" / "cfg.txt", "out/use.txt",
          @["tree", "same"])], true)
    check run().resultOf("use").launched
    let again = run()
    check again.resolved("tree")
    check again.resultOf("same").launched
    check again.resolved("use")

  when not defined(windows):
    proc created(p, id, script, output, depfile: string;
                 deps = @["between"]; cacheable = true): string =
      ## A fragment's record of a shell step after "between", with the make
      ## depfile it writes as its evidence. The step is content-checked.
      var spec = initCreatedActionSpec(id, [Shell, "-c", script])
      spec.cwd = p
      spec.outputs = @[output]
      spec.inputs = @["m.txt"]
      spec.deps = deps
      spec.cacheable = cacheable
      spec.actionCachePolicy = ffpChecksum
      spec.policyKind = CreatedActionMakeDepfile
      spec.policyDepfiles = @[depfile]
      spec.env = @["PATH=" & getEnv("PATH")]
      spec.isolateHostEnvironment = true
      "create-action\t" & createActionRecord(spec) & "\ndep\tcreator\t" & id &
        "\n"

    proc runCreated(p, record: string; kept: var Table[string, string];
                    rewritten = false): BuildRunResult =
      ## "tree" is above "between" and nothing else needs it, so it is served
      ## without its files; so is the step that rewrites a file in there, if
      ## there is one. "creator" adds the step of `record`, waits for it and
      ## runs in every build.
      writeFile(p / "steps.rbdyn", "repro-dynamic-graph-v1\n" & record)
      var above = @[treeAction(p)]
      if rewritten:
        above.add(copyAction(p, "rewrite", p / "m.txt", "tree/cfg.txt",
          @["tree"]))
      result = build(p, above & @[
        copyAction(p, "between", p / "b.txt", "out/between.txt",
          @[above[^1].id]),
        action("creator", [Shell, "-c", ":"], cwd = p, cacheable = false,
          dynamicDepsFile = "steps.rbdyn",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())],
        true, restorerOf(kept, "\x00"))
      keepFiles(p, kept)

    proc newProject(name: string): string =
      result = TmpDir / name / "proj"
      for d in ["pkg", "out"]:
        createDir(result / d)
      for f in ["pkg/cfg.txt", "m.txt", "b.txt"]:
        writeFile(result / f, f)
      createSymlink("tree", result / "inc")

    proc forgetOutputs(p: string) =
      for d in ["tree", ".repro", "out"]:
        removeDir(p / d)
      createDir(p / "out")

    test "a step created during the build is shared once what it reads is there":
      let p = newProject("created")
      let record = created(p, "use", "cp m.txt out/use.txt && " &
        "echo 'out/use.txt: m.txt inc/cfg.txt' > out/use.d", "out/use.txt",
        "out/use.d")
      var kept = initTable[string, string]()
      check runCreated(p, record, kept).resultOf("use").launched
      forgetOutputs(p)
      let again = runCreated(p, record, kept)
      check again.resolved("tree")
      check again.resolved("use")
      check not again.resultOf("use").launched

    test "a directory and a file rewritten in it are put back in that order":
      let p = newProject("both")
      let record = created(p, "use", "cp tree/cfg.txt out/use.txt && " &
        "echo 'out/use.txt: tree/cfg.txt' > out/use.d", "out/use.txt",
        "out/use.d")
      var kept = initTable[string, string]()
      discard runCreated(p, record, kept, rewritten = true)
      check readFile(p / "out" / "use.txt") == "m.txt"
      forgetOutputs(p)
      let again = runCreated(p, record, kept, rewritten = true)
      check again.resolved("tree")
      check again.resolved("rewrite")
      check readFile(p / "tree" / "cfg.txt") == "m.txt"
      check readFile(p / "out" / "use.txt") == "m.txt"

    test "a step created during the build finds what the last writer left":
      # It names "tree" alone; "rewrite" is put back with it all the same.
      # Nothing the build knows of at its start needs either.
      let p = newProject("named")
      let record = created(p, "use", "cat tree/cfg.txt > out/use.txt && " &
        "echo 'out/use.txt: tree/cfg.txt' > out/use.d", "out/use.txt",
        "out/use.d").replace("between", "above")
      var kept = initTable[string, string]()
      proc run(): BuildRunResult =
        writeFile(p / "steps.rbdyn", "repro-dynamic-graph-v1\n" & record)
        result = build(p, @[treeAction(p),
          copyAction(p, "above", p / "b.txt", "out/above.txt", @["tree"]),
          copyAction(p, "rewrite", p / "m.txt", "tree/cfg.txt", @["tree"]),
          copyAction(p, "after", p / "b.txt", "out/after.txt", @["rewrite"]),
          action("creator", [Shell, "-c", ":"], cwd = p, cacheable = false,
            dynamicDepsFile = "steps.rbdyn",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())],
          true, restorerOf(kept, "\x00"))
        keepFiles(p, kept)
      discard run()
      check readFile(p / "out" / "use.txt") == "m.txt"
      forgetOutputs(p)
      let again = run()
      check again.resolved("tree")
      check again.resolved("rewrite")
      check readFile(p / "tree" / "cfg.txt") == "m.txt"
      check readFile(p / "out" / "use.txt") == "m.txt"

    test "a step created during the build with no order to the directory":
      let p = newProject("free")
      let record = created(p, "add", "mkdir -p tree && " &
        "cp m.txt tree/extra.txt && echo 'tree/extra.txt: m.txt' > out/add.d",
        "tree/extra.txt", "out/add.d").replace("between", "free")
      var kept = initTable[string, string]()
      proc run(whole: bool): BuildRunResult =
        writeFile(p / "steps.rbdyn", "repro-dynamic-graph-v1\n" & record)
        var actions = @[copyAction(p, "free", p / "b.txt", "out/free.txt"),
          action("creator", [Shell, "-c", ":"], cwd = p, cacheable = false,
            deps = (if whole: @["tree"] else: @[]),
            dynamicDepsFile = "steps.rbdyn",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())]
        if whole:
          actions.insert(treeAction(p))
        result = build(p, actions, true, restorerOf(kept, "\x00"))
        keepFiles(p, kept)
      # Alone in its place, the step has a record that could be served.
      check run(false).resultOf("add").portable
      forgetOutputs(p)
      check run(false).resolved("add")
      forgetOutputs(p)
      discard run(true)
      forgetOutputs(p)
      let again = run(true)
      check again.resolved("tree")   # looked up before "add" was there
      check not again.resolved("add")
      check readFile(p / "tree" / "cfg.txt") == "pkg/cfg.txt"
      check readFile(p / "tree" / "extra.txt") == "m.txt"

    for way in ["touched by the step", "put back by the ordinary lookup",
        "put back where nothing stood"]:
      test "a later step's file is not recorded as the directory's, " & way:
        let p = newProject("left")
        let touching = way == "touched by the step"
        var kept = initTable[string, string]()
        proc run(content: string): BuildRunResult =
          writeFile(p / "pkg" / "cfg.txt", content)
          let tree = action("tree", [Shell, "-c",
              "mkdir -p tree && cat pkg/cfg.txt > tree/cfg.txt && " &
              (if touching: "chmod -R u+w tree && touch tree/* && " else: "") &
              "echo 'tree: pkg/cfg.txt' > out/tree.d"],
            cwd = p, inputs = ["pkg/cfg.txt"], outputs = ["tree"],
            depfile = "out/tree.d", cacheable = true,
            actionCachePolicy = ffpChecksum,
            env = ["PATH=" & getEnv("PATH")],
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
          result = build(p, @[tree, copyAction(p, "add", p / "m.txt",
            "tree/extra.txt", @["tree"])], true, restorerOf(kept, "\x00"))
          keepFiles(p, kept)
        check run("one").resultOf("tree").portable
        let second = run("another")
        check second.resultOf("tree").launched
        check not second.resultOf("tree").portable
        if not touching:
          if way == "put back where nothing stood":
            forgetOutputs(p)
          else:
            check run("one").resolved("tree")
          let back = run("another")
          check not back.resultOf("tree").launched
          check not back.resolved("tree")
          check not back.resultOf("tree").portable
          check readFile(p / "tree" / "cfg.txt") == "another"
          check readFile(p / "tree" / "extra.txt") == "m.txt"

    for reads in [false, true]:
      test "a directory nobody needs that cannot be put back fails no step" &
          (if reads: ", nor drops a hit of one after it" else: ""):
        let p = newProject("nobytes")
        let above = if reads: "tree" else: "above"
        let record = created(p, "add", "mkdir -p tree && " &
          "cp m.txt tree/extra.txt && " &
          "echo 'tree/extra.txt: m.txt' > out/add.d", "tree/extra.txt",
          "out/add.d").replace("between", above)
        var kept = initTable[string, string]()
        proc run(lost: string): BuildRunResult =
          writeFile(p / "steps.rbdyn", "repro-dynamic-graph-v1\n" & (
            # "creator" does not wait for "add" there: it would need "tree".
            if reads: record.replace("dep\tcreator\tadd\n", "")
            else: record.replace("above", "free")))
          result = build(p, @[treeAction(p),
            copyAction(p, "free", p / "b.txt", "out/free.txt"),
            copyAction(p, "above", p / "b.txt", "out/above.txt", @["tree"]),
            action("creator", [Shell, "-c", ":"], cwd = p, cacheable = false,
              dynamicDepsFile = "steps.rbdyn",
              governingLockIdentity = lockIdentityOutsideSolvedGraph())],
            true, restorerOf(kept, lost))
          keepFiles(p, kept)
        check run("\x00").resultOf("add").launched
        forgetOutputs(p)
        # Its manifest is a file of its own, whose bytes are lost.
        let again = run("tree.manifest")
        check again.resolved("tree")
        check again.trace.anyIt(it.actionId == "tree" and
          it.event == "portable-restore-failed")
        check again.resolved("add") == reads
        check readFile(p / "tree" / "extra.txt") == "m.txt"

    test "one output that cannot be put back does not keep others waiting":
      # "all" needs neither file, and is served. If "one" waited on, "last"
      # would have it put back over what "all" made.
      # "creator" does not wait for "all": it would need "tree" too.
      let p = newProject("rest")
      let records =
        created(p, "all", "mkdir -p gen && cp m.txt gen/x.txt && " &
          "echo 'gen: m.txt' > out/all.d", "gen", "out/all.d",
          @["tree", "one"]).replace("dep\tcreator\tall\n", "") &
        created(p, "last", "cat m.txt > out/last.txt && " &
          "echo 'out/last.txt: m.txt' > out/last.d", "out/last.txt",
          "out/last.d", @["one"], cacheable = false)
      var kept = initTable[string, string]()
      proc run(lost: string): BuildRunResult =
        writeFile(p / "steps.rbdyn", "repro-dynamic-graph-v1\n" & records)
        createDir(p / "gen")
        result = build(p, @[copyAction(p, "one", p / "b.txt", "gen/x.txt"),
          treeAction(p), # listed last, put back first
          copyAction(p, "after", p / "b.txt", "out/after.txt",
            @["tree", "one"]),
          action("creator", [Shell, "-c", ":"], cwd = p, cacheable = false,
            dynamicDepsFile = "steps.rbdyn",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())],
          true, restorerOf(kept, lost))
        keepFiles(p, kept)
      check run("\x00").resultOf("all").launched
      check readFile(p / "gen" / "x.txt") == "m.txt"
      forgetOutputs(p)
      removeDir(p / "gen")
      let again = run("tree.manifest")
      check again.resolved("all")
      check again.resolved("one")
      check readFile(p / "gen" / "x.txt") == "m.txt"

    test "a directory is put back before what a step created later wrote in it":
      let p = newProject("during")
      let record = created(p, "rewrite", "cp m.txt tree/cfg.txt && " &
        "echo 'tree/cfg.txt: m.txt' > out/rewrite.d", "tree/cfg.txt",
        "out/rewrite.d")
      var kept = initTable[string, string]()
      check runCreated(p, record, kept).resultOf("rewrite").launched
      check readFile(p / "tree" / "cfg.txt") == "m.txt"
      forgetOutputs(p)
      let again = runCreated(p, record, kept)
      check again.resolved("tree")
      check again.resolved("rewrite")
      check readFile(p / "tree" / "cfg.txt") == "m.txt"

  test "a step the reader does not depend on does not decide":
    let p = TmpDir / "unrelated" / "proj"
    for d in ["pkg", "out"]:
      createDir(p / d)
    writeFile(p / "pkg" / "cfg.txt", "A\n")
    writeFile(p / "m.txt", "A\n")
    proc run(): BuildRunResult =
      var after = copyAction(p, "after", p / "m.txt", "tree/cfg.txt", @["use"])
      after.cacheable = false
      build(p, @[treeAction(p),
        # Seen to look at the file, not declared: declaring it would make
        # the reader depend on "after".
        copyAction(p, "use", p / "m.txt", "out/use.txt", @["tree"]).observing(
          p / "tree" / "cfg.txt", p.parentDir / "use.rdep", listing = false),
        after], true)
    check run().resultOf("use").launched
    let again = run()
    check again.resultOf("after").launched
    check again.resolved("use")
