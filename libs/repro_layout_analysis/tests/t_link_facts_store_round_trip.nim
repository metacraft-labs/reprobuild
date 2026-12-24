## The derived store of link-graph facts gives back exactly what parsing
## gives: an artifact parsed once and recorded under its BLAKE3 digest is
## read back from SQLite with every section and symbol fact equal; a changed
## file (another digest) is parsed again; a copy at another path (same
## digest) is served from the store under its own path. The summaries also
## keep missing apart from zero: a number that could not be read is a JSON
## null with its reason, never 0.
##
## NO MOCKS: a real compiler builds the artifact, a real SQLite file holds it.

import std/[json, options, os, osproc, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_layout_analysis

suite "missing is not zero":
  test "a missing measure is null with a reason, a zero is 0":
    let zero = measured(0)
    let gone = missingMeasure("no section bytes")
    check zero["value"].getInt == 0
    check numberValue(zero).isSome
    check gone["value"].kind == JNull
    check gone["missing"].getStr == "no section bytes"
    check numberValue(gone).isNone

suite "link-facts store":
  setup:
    let cc = findExe("cc", followSymlinks = false)
    if cc.len == 0:
      skip("needs a C compiler")
    let dir = createTempDir("link_facts_", "")
    writeFile(dir / "a.c", "int a_value = 1; const char a_text[] = \"text\";\n" &
      "static int a_inner(int x) { return x + a_value; }\n" &
      "int a_api(int x) { return a_inner(x) * a_text[x & 3]; }\n" &
      "int a_api2(int x) { return a_api(x) - 1; }\n")
    writeFile(dir / "m.c", "extern int a_api2(int); int main(int c, char **v) { (void)v; return a_api2(c); }\n")
    discard execCmdEx(quoteShell(cc) & " -O1 -g -c a.c -o a.o && ar rcs liba.a a.o && " &
      quoteShell(cc) & " -O1 m.c liba.a -o app", workingDir = dir)
    let storePath = dir / "derived" / LinkFactsFileName

  teardown:
    removeDir(dir)

  test "a recorded artifact reads back equal, keyed by its digest":
    for artifact in [dir / "app", dir / "liba.a", dir / "a.o"]:
      var store = openLinkFactsStore(storePath)
      let parsed = loadArtifact(artifact, store)
      check not parsed.fromStore
      check parsed.units.len >= 1
      store.close()
      store = openLinkFactsStore(storePath)
      var cached = loadArtifact(artifact, store)
      store.close()
      check cached.fromStore
      check cached.digest == parsed.digest
      cached.fromStore = false
      check cached == parsed
    var store = openLinkFactsStore(storePath)
    check store.storedArtifactCount == 3
    # Same bytes at another path: served from the store, under its own path.
    copyFile(dir / "app", dir / "app-copy")
    let copy = loadArtifact(dir / "app-copy", store)
    check copy.fromStore
    check copy.path == dir / "app-copy"
    # Changed bytes: parsed again.
    let f = open(dir / "app-copy", fmAppend)
    f.write("\0")
    f.close()
    let changed = loadArtifact(dir / "app-copy", store)
    check not changed.fromStore
    check store.storedArtifactCount == 4
    store.close()
