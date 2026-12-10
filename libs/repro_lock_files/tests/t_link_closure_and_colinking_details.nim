## The link closure, the co-linking check and the split report, at the
## details the solver-driven scenario cases do not isolate.
##
## Each case pins one promise the `diamond` module states in its doc comments:
##
##   * a link closure follows LINK edges only (`buildDeps:`), keeps the full
##     path from the binary and the package that declared the last edge,
##     terminates on a cycle, and starts under a root package's pin;
##   * a conflict is one binary linking one library at two or more KNOWN
##     versions, lists one representative per version (the first path that
##     reached it), in version order, and cites a `file:line` only for a
##     DECLARED `multiVersion`, never for an inherited one;
##   * "unification was attempted and failed" is phrased in the constraints'
##     own terms, each distinct range once;
##   * a split report names every version, constraint and lock file, sorted,
##     ignores unknown versions and empty lock-file names, and prints a
##     `forced by:` line only when something forced it;
##   * language spellings and padding reach the named convention, an empty
##     language is `(unspecified)`, and every JVM language is one version per
##     classpath;
##   * the conversion to propagation packages keeps each edge's list and each
##     package's pin.
##
## ## Test-double policy: NO mocks, doubles, or fakes
##
## The closures are walked by the real `linkClosures`; the version oracle is
## a plain table lookup standing in for the solver's answer, which these
## cases are not about.

import std/[strutils, tables, unittest]

import repro_lock_files

const
  LibFoo = "libfoo"

type VersionOf = proc(demander, library, lockFile: string): string {.closure.}

proc versionTable(t: openArray[(string, string)]): VersionOf =
  ## The solved version per (demander, library). `lockFile` plays no part
  ## in these cases.
  var tbl = initTable[string, string]()
  for (k, v) in t: tbl[k] = v
  result = proc(demander, library, lockFile: string): string =
    tbl.getOrDefault(demander & "->" & library, "1.0")

proc reached(library, version: string; path: seq[string];
             constraint = ""): ReachedInstance =
  var versions: seq[string] = @[""]
  for i in 1 ..< path.len: versions.add("")
  ReachedInstance(library: library, version: version, lockFile: "default",
    path: path, pathVersions: versions, constraint: constraint,
    demander: path[^2])

proc closureOf(instances: varargs[ReachedInstance]): LinkClosure =
  LinkClosure(binary: "app", package: "app", lockFile: "default",
    reached: @instances)

proc solved(version, lockFile, constraint: string): SolvedInstance =
  SolvedInstance(library: LibFoo, version: version, lockFile: lockFile,
    constraint: constraint)

proc noVersions(): VersionOf =
  versionTable(newSeq[(string, string)]())

suite "link closure: what a binary's link edges reach":

  test "runtime and native dependencies are not in the link closure":
    let pkgs = [
      linkPackage("app", [linkDep("libssl", platform = dpRuntime),
        linkDep("protoc", platform = dpNative),
        linkDep(LibFoo, ">=1")])]
    let c = linkClosures([PropRoot(artifact: "app", package: "app")], pkgs,
      noVersions())
    check c.len == 1
    check c[0].reached.len == 1
    check c[0].reached[0].library == LibFoo

  test "the path runs from the binary, and the demander is the last hop's":
    let pkgs = [
      linkPackage("app", [linkDep("libimaging", "^3")]),
      linkPackage("libimaging", [linkDep(LibFoo, ">=2.0")])]
    let c = linkClosures([PropRoot(artifact: "app", package: "app")], pkgs,
      versionTable([("app->libimaging", "3.1.0"),
                    ("libimaging->" & LibFoo, "2.4")]))
    let leaf = c[0].reached[1]
    check leaf.library == LibFoo
    check leaf.path == @["app", "libimaging", LibFoo]
    check leaf.pathVersions == @["", "3.1.0", "2.4"]
    check leaf.demander == "libimaging"
    check leaf.constraint == ">=2.0"

  test "a dependency cycle terminates":
    let pkgs = [
      linkPackage("app", [linkDep("a")]),
      linkPackage("a", [linkDep("b")]),
      linkPackage("b", [linkDep("a")])]
    let c = linkClosures([PropRoot(artifact: "app", package: "app")], pkgs,
      noVersions())
    var libs: seq[string] = @[]
    for r in c[0].reached: libs.add(r.library)
    check libs == @["a", "b"]

  test "a pinned root package's closure is under its pin":
    let pkgs = [linkPackage("protoc", pinnedLockFile = HostToolsLockFileName)]
    let c = linkClosures([PropRoot(artifact: "protoc", package: "protoc",
      lockFile: "targetRuntime")], pkgs, noVersions())
    check c[0].lockFile == HostToolsLockFileName

  test "a package's default language is C":
    let p = linkPackage(LibFoo)
    check p.language == "c"
    check resolveMultiVersion(LibraryMultiVersion(library: LibFoo,
      language: p.language)).convention.language == "c"

  test "the propagation view keeps each edge's list and the pin":
    let props = asPropPackages([linkPackage("tool",
      [linkDep("protoc", platform = dpNative), linkDep(LibFoo)],
      pinnedLockFile = HostToolsLockFileName)])
    check props[0].pinnedLockFile == HostToolsLockFileName
    check props[0].deps[0].platform == dpNative
    check props[0].deps[1].platform == dpTarget

suite "co-linking: which closures conflict, and how it is reported":

  test "an instance with no known version is not a second version":
    let conflicts = findColinkingConflicts([closureOf(
      reached(LibFoo, "1.0", @["app", LibFoo]),
      reached(LibFoo, "", @["app", "mid", LibFoo]))], [linkPackage(LibFoo)])
    check conflicts.len == 0

  test "one representative per version, the first path, in version order":
    let conflicts = findColinkingConflicts([closureOf(
      reached(LibFoo, "2.0", @["app", "b", LibFoo], ">=2"),
      reached(LibFoo, "1.0", @["app", "a", LibFoo], "<2"),
      reached(LibFoo, "1.0", @["app", "c", LibFoo], "<2"))],
      [linkPackage(LibFoo)])
    check conflicts.len == 1
    let reps = conflicts[0].instances
    check reps.len == 2
    check reps[0].version == "1.0"
    check reps[0].path == @["app", "a", LibFoo]
    check reps[1].version == "2.0"
    let text = renderColinkingError(conflicts[0])
    check text.find("libfoo 1.0\n") < text.find("libfoo 2.0\n")

  test "an inherited policy cites no declaration site":
    let conflicts = findColinkingConflicts([closureOf(
      reached(LibFoo, "1.0", @["app", "a", LibFoo]),
      reached(LibFoo, "2.0", @["app", "b", LibFoo]))],
      [linkPackage(LibFoo, sourceFile = "libs/libfoo/repro.nim",
        sourceLine = 3)])
    check conflicts.len == 1
    check conflicts[0].resolution.inherited
    check conflicts[0].declSite == ""

  test "a declared policy cites its declaration site":
    let conflicts = findColinkingConflicts([closureOf(
      reached(LibFoo, "1.0", @["app", "a", LibFoo]),
      reached(LibFoo, "2.0", @["app", "b", LibFoo]))],
      [linkPackage(LibFoo, multiVersion = mvForbidden,
        sourceFile = "libs/libfoo/repro.nim", sourceLine = 3)])
    check conflicts[0].declSite == "libs/libfoo/repro.nim:3"

  test "a path names each hop's version and the last hop's constraint":
    var viaA = reached(LibFoo, "1.0", @["app", "a", LibFoo], "<2")
    viaA.pathVersions = @["", "3.1.0", "1.0"]
    let conflicts = findColinkingConflicts([closureOf(viaA,
      reached(LibFoo, "2.0", @["app", "b", LibFoo], ">=2"))],
      [linkPackage(LibFoo)])
    let text = renderColinkingError(conflicts[0])
    checkpoint(text)
    check "      app  ->  a 3.1.0  ->  libfoo <2\n" in text
    check "      app  ->  b  ->  libfoo >=2\n" in text

suite "co-linking: the unification-failure sentence":

  test "no ranges at all":
    check unificationFailureText([reached(LibFoo, "1.0", @["app", LibFoo])]) ==
      "unification was attempted and failed"

  test "one distinct range, however many demanders wrote it":
    check unificationFailureText([
      reached(LibFoo, "1.0", @["app", "a", LibFoo], "^1"),
      reached(LibFoo, "2.0", @["app", "b", LibFoo], "^1")]) ==
      "unification was attempted and failed: `^1` cannot be satisfied by " &
      "one version here"

  test "two ranges are `both`":
    check unificationFailureText([
      reached(LibFoo, "1.0", @["app", "a", LibFoo], "<2"),
      reached(LibFoo, "2.0", @["app", "b", LibFoo], ">=2")]) ==
      "unification was attempted and failed: no version satisfies both " &
      "`<2` and `>=2`"

  test "three ranges are `all of`":
    check unificationFailureText([
      reached(LibFoo, "1.0", @["app", "a", LibFoo], "<2"),
      reached(LibFoo, "2.0", @["app", "b", LibFoo], ">=2"),
      reached(LibFoo, "3.0", @["app", "c", LibFoo], ">=3")]) ==
      "unification was attempted and failed: no version satisfies all of " &
      "`<2` and `>=2` and `>=3`"

suite "split report":

  test "versions, constraints and lock files are sorted":
    let splits = findSplits([
      solved("2.0", "targetRuntime", ">=2"),
      solved("1.0", "hostTools", "<2")])
    check splits.len == 1
    check splits[0].versions == @["1.0", "2.0"]
    check splits[0].constraints == @["<2", ">=2"]
    check splits[0].lockFiles == @["hostTools", "targetRuntime"]

  test "an unknown version and an empty lock-file name are ignored":
    let splits = findSplits([
      solved("1.0", "", ""),
      solved("", "default", ""),
      solved("2.0", "default", "")])
    check splits.len == 1
    check splits[0].versions == @["1.0", "2.0"]
    check splits[0].lockFiles == @["default"]
    check findSplits([solved("1.0", "default", ""),
      solved("", "hostTools", "")]).len == 0

  test "the count is the number of versions, and no constraint, no line":
    let splits = findSplits([
      solved("1.0", "default", ""), solved("2.0", "default", ""),
      solved("3.0", "default", "")])
    let text = renderSplitReport(splits[0])
    checkpoint(text)
    check text.startsWith("note: `libfoo` was split into 3 instances\n")
    check "forced by:" notin text

suite "language conventions":

  test "padding and letter case reach the named convention":
    check languageConventionFor(" Python ").language == "python"
    check languageConventionFor("TS").language == "typescript"
    check languageConventionFor("python3").language == "python"

  test "an empty language is `(unspecified)` and forbidden":
    let c = languageConventionFor("")
    check c.language == "(unspecified)"
    check c.policy == mvForbidden

  test "every JVM language is one version per classpath":
    for lang in ["java", "kotlin", "scala", "clojure", "groovy"]:
      checkpoint(lang)
      check languageConventionFor(lang).policy == mvForbidden

  test "a blank Cargo `links` value is no `links` key":
    let r = resolveMultiVersion(LibraryMultiVersion(library: "serde",
      language: "rust", cargoLinks: "   "))
    check r.policy == mvAllowed
