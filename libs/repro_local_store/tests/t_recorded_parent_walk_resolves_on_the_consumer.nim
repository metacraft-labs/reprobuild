## A read recorded through `..` is checked where the consumer's own filesystem
## resolves it, not at the lexical fold of its spelling.
##
## A compile that does `#include "walkdir/../walk.h"` is recorded with that
## spelling (`project:src/walkdir/../walk.h`). On POSIX the kernel resolves
## each `..` after the links before it, so if `src/walkdir` is a link on the
## consumer, the consumer's compile reads a different file. The consumer must
## then check that file and miss. Folding the spelling lexically to
## `src/walk.h` checks the file the producer read, which is unchanged, and
## substitutes stale outputs (found by the M17 §8 corpus's first blind case).
##
## On Windows the Win32 path layer folds `..` lexically before any link is
## followed, so the action itself reads the folded path, and the lexical fold
## is the right check there. Only the mapping is asserted on Windows.
##
## Falsifier: `toPhysicalPath` joining with Nim's `/` (which folds `..`)
## makes the first case hit and fails it.
##
## MOCK POLICY: none. Real files and links in temporary directories, and the
## store's own record and lookup procs.

import std/[options, os, tempfiles, unittest]

import repro_core/paths
import repro_local_store/portable_fingerprint
import repro_local_store/portable_memo

proc roots(project: string): seq[LogicalRoot] =
  @[LogicalRoot(label: "project", path: project, kind: lrkTracked)]

proc tree(base: string): string =
  ## A project with `src/walkdir/` (a directory) and `src/walk.h`.
  result = base / "p"
  createDir(result / "src" / "walkdir")
  writeFile(result / "src" / "walk.h", "#define WALK 1\n")

proc execute(project: string): PortableMemoRecord =
  ## The record an action makes that read `src/walkdir/../walk.h`, spelled
  ## so, as the monitor reports it, and wrote `out/probes.i`.
  let spelled = project & "/src/walkdir/../walk.h"
  let fp = computePortableFingerprint(roots(project), argv = @["cc", "-E"],
    cwd = project, env = @[], declaredInputs = @[], reads = @[spelled],
    probes = @[], enumerations = @[])
  doAssert fp.portable
  createDir(project / "out")
  writeFile(project / "out" / "probes.i", "probes(" & readFile(spelled) & ")")
  let outs = portableOutputs(roots(project), [project / "out" / "probes.i"])
  doAssert outs.portable
  newPortableMemoRecord(fp.weakHex, fp.inputs, fp.strongHex, outs.outputs,
    ffpChecksum, elComplete, MonitoredEvidence)

suite "a recorded parent walk is checked where the consumer resolves it":

  test "the record keeps the spelling, and the mapping keeps it too":
    let base = createTempDir("repro-walk-map-", "")
    defer: removeDir(base)
    let project = tree(base)
    let produced = execute(project)
    var spelledInputs = 0
    for input in produced.inputs:
      if input.path == "project:src/walkdir/../walk.h": inc spelledInputs
    check spelledInputs == 1
    let mapped = toPhysicalPath(roots(project),
      "project:src/walkdir/../walk.h")
    check mapped.isSome
    when defined(windows):
      check mapped.get() == project / "src" / "walk.h"
    else:
      check mapped.get() == project & "/src/walkdir/../walk.h"

  test "a spelling that climbs above its root keeps its spelling":
    # `#include "../../site.h"` from `src/` is recorded under the root it
    # was spelled in, and reaches the same place relative to any root. A
    # relative part starting with a separator is never recorded.
    let base = createTempDir("repro-walk-climb-", "")
    defer: removeDir(base)
    let project = tree(base)
    let mapped = toPhysicalPath(roots(project), "project:src/../../site.h")
    check mapped.isSome
    when not defined(windows):
      check mapped.get() == project & "/src/../../site.h"
    check toPhysicalPath(roots(project), "project:/etc/x").isNone

  when not defined(windows):
    test "a directory the walk climbed out of, now a link, misses":
      let a = createTempDir("repro-walk-a-", "")
      let b = createTempDir("repro-walk-b-", "")
      let store = createTempDir("repro-walk-store-", "")
      defer:
        removeDir(a)
        removeDir(b)
        removeDir(extendedPath(store))
      let produced = execute(tree(a))
      recordMemo(store, produced)
      let consumer = tree(b)
      # `src/walk.h` is unchanged; the walk now lands on `alt/walk.h`.
      createDir(consumer / "alt" / "x")
      writeFile(consumer / "alt" / "walk.h", "#define WALK 2\n")
      removeDir(consumer / "src" / "walkdir")
      createSymlink("../alt/x", consumer / "src" / "walkdir")
      check readFile(consumer & "/src/walkdir/../walk.h") == "#define WALK 2\n"
      check lookupMemo(store, roots(consumer), produced.weakHex).isNone

    test "control: the same tree on the consumer hits":
      let a = createTempDir("repro-walk-ctl-a-", "")
      let b = createTempDir("repro-walk-ctl-b-", "")
      let store = createTempDir("repro-walk-ctl-store-", "")
      defer:
        removeDir(a)
        removeDir(b)
        removeDir(extendedPath(store))
      let produced = execute(tree(a))
      recordMemo(store, produced)
      check lookupMemo(store, roots(tree(b)), produced.weakHex).isSome

    test "a link the walk lands through on both sides, unchanged, hits":
      # A walk that already climbed through a link on the producer: the
      # same link on the consumer lands the same way.
      let a = createTempDir("repro-walk-lnk-a-", "")
      let b = createTempDir("repro-walk-lnk-b-", "")
      let store = createTempDir("repro-walk-lnk-store-", "")
      defer:
        removeDir(a)
        removeDir(b)
        removeDir(extendedPath(store))
      proc linked(base: string): string =
        result = tree(base)
        createDir(result / "alt" / "x")
        writeFile(result / "alt" / "walk.h", "#define WALK 3\n")
        removeDir(result / "src" / "walkdir")
        createSymlink("../alt/x", result / "src" / "walkdir")
      let produced = execute(linked(a))
      recordMemo(store, produced)
      check lookupMemo(store, roots(linked(b)), produced.weakHex).isSome
