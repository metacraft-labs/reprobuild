## Portable fingerprints (Cache-Scope Phase 3, P3.1) — the validation named in
## the plan: the same action run from two checkouts at different absolute
## paths yields byte-identical portable weak and strong fingerprints; editing
## an input's CONTENT changes the strong fingerprint (touching its mtime does
## not); an input outside every logical root marks the action non-portable;
## untracked roots do not contribute.

import std/[os, strutils, tempfiles, times, unittest]

import repro_local_store/portable_fingerprint
from repro_core/paths import extendedPath

proc checkout(base: string): string =
  ## A tiny "project" with one source file and one data file.
  result = base / "work" / "project"
  createDir(result / "src")
  writeFile(result / "src" / "main.c", "int main(void) { return 0; }\n")
  writeFile(result / "closure.manifest", "a 111 https://x/a.tgz\n")

proc fingerprintOf(project, toolstore, system: string;
                   extraRead = ""): PortableFingerprint =
  let roots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked),
    LogicalRoot(label: "toolstore", path: toolstore, kind: lrkTracked),
    LogicalRoot(label: "system", path: system, kind: lrkUntracked)]
  var reads = @[project / "src" / "main.c", project / "closure.manifest",
    toolstore / "cc" / "bin" / "cc.exe", system / "kernel32.dll"]
  if extraRead.len > 0:
    reads.add(extraRead)
  computePortableFingerprint(roots,
    argv = @[toolstore / "cc" / "bin" / "cc.exe", "-c",
      project / "src" / "main.c", "-o", project / "out" / "main.o"],
    cwd = project,
    env = @[("CFLAGS", "-I" & project / "include"), ("LANG", "C")],
    declaredInputs = @[project / "src" / "main.c"],
    reads = reads,
    probes = @[project / "include" / "missing.h"],
    enumerations = @[project / "src"])

proc toolstore(base: string): string =
  result = base / "store"
  createDir(result / "cc" / "bin")
  writeFile(result / "cc" / "bin" / "cc.exe", "compiler-bytes-v1")

suite "portable fingerprints":

  test "a project root under /dev/shm names its files; the /dev system root takes the rest":
    let roots = @[
      LogicalRoot(label: "system-/dev", path: "/dev", kind: lrkUntracked),
      LogicalRoot(label: "project", path: "/dev/shm/build", kind: lrkTracked)]
    let input = toLogicalPath(roots, "/dev/shm/build/src/input.txt")
    check input.kind == lpkTracked
    check input.label == "project"
    check input.rel == "src/input.txt"
    check toLogicalPath(roots, "/dev/shm/build").kind == lpkTracked
    check toLogicalPath(roots, "/dev/shm/other/input.txt").kind == lpkUntracked
    check toLogicalPath(roots, "/dev/shm/sem.mp-1").kind == lpkUntracked
    check toLogicalPath(roots, "/dev/urandom").kind == lpkUntracked

  test "two checkouts at different absolute paths agree exactly":
    let a = createTempDir("repro-pfp-a-", "")
    let b = createTempDir("repro-pfp-bbbbbbbb-", "")
    defer:
      removeDir(a)
      removeDir(b)
    let fa = fingerprintOf(checkout(a), toolstore(a), a / "sys")
    let fb = fingerprintOf(checkout(b), toolstore(b), b / "sys")
    check fa.portable
    check fb.portable
    check fa.weakHex == fb.weakHex
    check fa.strongHex == fb.strongHex
    check fa.inputs == fb.inputs
    # And no physical path leaked into the logical inputs.
    for input in fa.inputs:
      check a.replace('\\', '/') notin input.path
      check input.path.startsWith("project:") or
        input.path.startsWith("toolstore:")

  test "editing an input's content changes the strong fingerprint only":
    let a = createTempDir("repro-pfp-edit-", "")
    defer: removeDir(a)
    let project = checkout(a)
    let store = toolstore(a)
    let before = fingerprintOf(project, store, a / "sys")
    writeFile(project / "closure.manifest", "a 222 https://x/a.tgz\n")
    let after = fingerprintOf(project, store, a / "sys")
    check before.weakHex == after.weakHex      # static description unchanged
    check before.strongHex != after.strongHex  # observed content changed

  test "a toolchain change is an input change":
    let a = createTempDir("repro-pfp-tool-", "")
    defer: removeDir(a)
    let project = checkout(a)
    let store = toolstore(a)
    let before = fingerprintOf(project, store, a / "sys")
    writeFile(store / "cc" / "bin" / "cc.exe", "compiler-bytes-v2")
    let after = fingerprintOf(project, store, a / "sys")
    check before.strongHex != after.strongHex

  test "an mtime-only change does not move the portable identity":
    let a = createTempDir("repro-pfp-mtime-", "")
    defer: removeDir(a)
    let project = checkout(a)
    let store = toolstore(a)
    let before = fingerprintOf(project, store, a / "sys")
    setLastModificationTime(project / "src" / "main.c",
      getTime() - initDuration(days = 3))
    let after = fingerprintOf(project, store, a / "sys")
    check before.strongHex == after.strongHex

  test "an input outside every logical root makes the action non-portable":
    let a = createTempDir("repro-pfp-outside-", "")
    let stray = createTempDir("repro-pfp-stray-", "")
    defer:
      removeDir(a)
      removeDir(stray)
    writeFile(stray / "host.cfg", "x")
    let f = fingerprintOf(checkout(a), toolstore(a), a / "sys",
      extraRead = stray / "host.cfg")
    check not f.portable
    check f.strongHex == ""
    check "host.cfg" in f.reason

  test "probing a directory ABOVE a root is implied, not an input":
    ## A shell resolves a path one component at a time, probing `M:\m`, then
    ## `M:\m\dev`, ... Each answer is "present" wherever the root exists, so
    ## it says where this host keeps the checkout, not what the build read.
    let a = createTempDir("repro-pfp-ancestor-", "")
    let stray = createTempDir("repro-pfp-unrelated-", "")
    defer:
      removeDir(a)
      removeDir(stray)
    let project = checkout(a)
    let roots = @[
      LogicalRoot(label: "project", path: project, kind: lrkTracked)]
    proc probing(probes: seq[string]): PortableFingerprint =
      computePortableFingerprint(roots, @["sh", "-c", "true"], project, @[],
        @[], reads = @[project / "src" / "main.c"], probes = probes,
        enumerations = @[])
    let plain = probing(@[])
    let withAncestors = probing(@[a, a / "work", project.parentDir])
    check withAncestors.portable
    check withAncestors.strongHex == plain.strongHex
    # A probe elsewhere up the tree is keyed relative to the ancestry
    # (`^project:...`), and whether it exists still counts.
    let strayProbe = probing(@[stray])
    check strayProbe.portable
    check strayProbe.strongHex != plain.strongHex
    # An ancestor's LISTING is how this host lays out everything else stored
    # above the project; it contributes nothing, like the probe.
    let enumerated = computePortableFingerprint(roots, @["sh"], project, @[],
      @[], reads = @[], probes = @[], enumerations = @[a / "work"])
    let bare = computePortableFingerprint(roots, @["sh"], project, @[],
      @[], reads = @[], probes = @[], enumerations = @[])
    check enumerated.portable
    check enumerated.strongHex == bare.strongHex

  test "upward probes for fixed names agree across checkout depths":
    ## node walks up from the project for `node_modules` / `package.json`,
    ## probing every ancestor. Two checkouts at different depths probe
    ## different absolute paths and different NUMBERS of them; what both
    ## learn is whether the name exists anywhere up the tree.
    let a = createTempDir("repro-pfp-upward-a-", "")
    let b = createTempDir("repro-pfp-upward-b-", "")
    defer:
      removeDir(a)
      removeDir(b)
    let projectA = a / "x" / "proj"
    let projectB = b / "y" / "z" / "proj"
    for p in [projectA, projectB]:
      createDir(p / "src")
      writeFile(p / "src" / "main.js", "1\n")
    proc upward(project: string; ancestors: seq[string]): PortableFingerprint =
      var probes: seq[string] = @[]
      for dir in ancestors:
        probes.add(dir / "node_modules")
      computePortableFingerprint(
        @[LogicalRoot(label: "project", path: project, kind: lrkTracked)],
        @["node", "main.js"], project, @[], @[],
        reads = @[project / "src" / "main.js"], probes = probes,
        enumerations = @[])
    let fa = upward(projectA, @[a / "x", a])
    let fb = upward(projectB, @[b / "y" / "z", b / "y", b])
    check fa.portable
    check fb.portable
    check fa.strongHex == fb.strongHex
    # A `node_modules` above one checkout changes what node would resolve
    # there, and so its identity.
    createDir(a / "node_modules")
    check upward(projectA, @[a / "x", a]).strongHex != fb.strongHex

  test "a failed read outside every root is a probe of an absent path":
    ## cargo OPENS `<dir>/.cargo/config` in every directory from its working
    ## directory up to `/`; each open fails. What the open learned is that
    ## the file is not there, as a failed `stat` would, so it is named and
    ## identified as the probe (`^project:.cargo/config`, absent) and two
    ## checkouts at different depths agree. Only when the caller knows what
    ## the action wrote and removed: a file it read and then deleted is
    ## absent now but was read with content.
    let a = createTempDir("repro-pfp-absent-read-a-", "")
    let b = createTempDir("repro-pfp-absent-read-b-", "")
    defer:
      removeDir(a)
      removeDir(b)
    let projectA = a / "x" / "proj"
    let projectB = b / "y" / "z" / "proj"
    for p in [projectA, projectB]:
      createDir(p / "src")
      writeFile(p / "src" / "main.rs", "fn main() {}\n")
    proc configSearch(project: string; ancestors: seq[string];
                      known = true; changed: seq[string] = @[]):
        PortableFingerprint =
      var reads = @[project / "src" / "main.rs"]
      for dir in ancestors:
        reads.add(dir / ".cargo" / "config")
      computePortableFingerprint(
        @[LogicalRoot(label: "project", path: project, kind: lrkTracked)],
        @["cargo", "build"], project, @[], @[], reads = reads, probes = @[],
        enumerations = @[], changesKnown = known, changed = changed)
    let ancestorsA = @[a / "x", a]
    let fa = configSearch(projectA, ancestorsA)
    let fb = configSearch(projectB, @[b / "y" / "z", b / "y", b])
    check fa.portable
    check fb.portable
    check fa.strongHex == fb.strongHex
    var probed = false
    for input in fa.inputs:
      if input.path == AncestorPrefix & "project:.cargo/config":
        probed = true
        check input.kind == pikProbe
        check input.digest == ProbeAbsent
    check probed
    # Without the action's writes and removals, the read stays a read.
    let unknown = configSearch(projectA, ancestorsA, known = false)
    check not unknown.portable
    check ".cargo/config" in unknown.reason
    # A path the action removed is not taken for an absence.
    let removed = configSearch(projectA, ancestorsA,
      changed = @[a / ".cargo" / "config"])
    check not removed.portable
    # So is a path beneath one it removed or renamed away, by components.
    let beneath = configSearch(projectA, ancestorsA, changed = @[a / ".cargo"])
    check not beneath.portable
    let sibling = configSearch(projectA, ancestorsA,
      changed = @[a / ".carg"])
    check sibling.portable
    # The name present at another level above the root: the probe would say
    # "present" while this read found nothing, and a host whose read finds
    # content there would hit. So the read stays a read.
    let nested = a / "x" / "y" / "proj"
    createDir(nested / "src")
    writeFile(nested / "src" / "main.rs", "fn main() {}\n")
    createDir(a / ".cargo")
    writeFile(a / ".cargo" / "config", "[build]\n")
    let elsewhere = configSearch(nested, @[a / "x" / "y"])
    check not elsewhere.portable
    check ".cargo/config" in elsewhere.reason
    removeDir(a / ".cargo")
    # A read that found content outside every root keeps the record here.
    createDir(a / ".cargo")
    writeFile(a / ".cargo" / "config", "[build]\n")
    let present = configSearch(projectA, ancestorsA)
    check not present.portable
    check ".cargo/config" in present.reason

  test "the observed environment is an input, by its logicalized value":
    ## A variable a process READ is an input whether or not the action
    ## declared it. A value naming a path in the project is the same on every
    ## checkout; one naming a host path is not; unset differs from set.
    let a = createTempDir("repro-pfp-env-a-", "")
    let b = createTempDir("repro-pfp-env-bbbbbbbb-", "")
    defer:
      removeDir(a)
      removeDir(b)
    proc withEnv(project: string; env: seq[ObservedEnv]): PortableFingerprint =
      createDir(project / "src")
      writeFile(project / "src" / "main.js", "1\n")
      computePortableFingerprint(
        @[LogicalRoot(label: "project", path: project, kind: lrkTracked)],
        @["node", "main.js"], project, @[], @[],
        reads = @[project / "src" / "main.js"], probes = @[],
        enumerations = @[], observedEnv = env)
    let pa = a / "proj"
    let pb = b / "proj"
    # A project-relative value: the same identity on both checkouts.
    let fa = withEnv(pa, @[ObservedEnv(name: "NODE_PATH", present: true,
      value: pa / "node_modules")])
    let fb = withEnv(pb, @[ObservedEnv(name: "NODE_PATH", present: true,
      value: pb / "node_modules")])
    check fa.portable
    check fa.strongHex == fb.strongHex
    # A host value differs, and so does unset.
    check withEnv(pa, @[ObservedEnv(name: "NODE_PATH", present: true,
      value: "C:/elsewhere/node_modules")]).strongHex != fa.strongHex
    check withEnv(pa, @[ObservedEnv(name: "NODE_PATH", present: false)
      ]).strongHex != fa.strongHex
    # And the variable is in the path set, so a lookup re-reads it.
    var named = false
    for input in fa.inputs:
      if input.kind == pikEnvironment and input.path == envInputKey("NODE_PATH"):
        named = true
    check named

  test "untracked roots do not contribute":
    let a = createTempDir("repro-pfp-untracked-", "")
    defer: removeDir(a)
    let f = fingerprintOf(checkout(a), toolstore(a), a / "sys")
    for input in f.inputs:
      check not input.path.startsWith("system:")

  test "probe and enumeration are content-free existence and membership":
    let a = createTempDir("repro-pfp-probe-", "")
    defer: removeDir(a)
    let project = checkout(a)
    let store = toolstore(a)
    let before = fingerprintOf(project, store, a / "sys")
    # The probed header now exists: a probe is an input.
    createDir(project / "include")
    writeFile(project / "include" / "missing.h", "")
    let probed = fingerprintOf(project, store, a / "sys")
    check before.strongHex != probed.strongHex
    # A new file in the enumerated directory changes membership.
    writeFile(project / "src" / "extra.c", "")
    let enumerated = fingerprintOf(project, store, a / "sys")
    check probed.strongHex != enumerated.strongHex

  test "nested roots resolve to the longest match":
    let roots = @[
      LogicalRoot(label: "workspace", path: "/w", kind: lrkTracked),
      LogicalRoot(label: "project", path: "/w/pkgs/gemini", kind: lrkTracked)]
    check toLogicalPath(roots, "/w/pkgs/gemini/repro.nim").label == "project"
    check toLogicalPath(roots, "/w/pkgs/gemini/repro.nim").rel == "repro.nim"
    check toLogicalPath(roots, "/w/reprobuild/libs/x.nim").label == "workspace"
    check toLogicalPath(roots, "/elsewhere/x").kind == lpkOutside

  test "a root matches only at a path-component boundary":
    let roots = @[
      LogicalRoot(label: "project", path: "/x/proj", kind: lrkTracked)]
    check toLogicalPath(roots, "/x/proj/f.c").label == "project"
    check toLogicalPath(roots, "/x/proj").label == "project"
    # A sibling whose name merely starts with the root's is outside it.
    check toLogicalPath(roots, "/x/proj2/f.c").kind == lpkOutside
    check toLogicalPath(roots, "/x/project/f.c").kind == lpkOutside

  test "a directory that cannot be listed has no membership, not an empty one":
    let a = createTempDir("repro-pfp-unlistable-", "")
    defer: removeDir(a)
    createDir(a / "empty")
    let empty = membershipHex(a / "empty")
    check empty.len > 0
    # Not there at all: no digest, rather than the empty directory's, which
    # would match a record made while the directory was empty.
    check membershipHex(a / "missing") == ""
    # A file where the directory was expected cannot be listed either.
    writeFile(a / "plain", "x")
    check membershipHex(a / "plain") == ""

  test "P3.2: identical trees at different absolute paths share an identity":
    let a = createTempDir("repro-pfp-tree-a-", "")
    let b = createTempDir("repro-pfp-tree-bbbbbb-", "")
    defer:
      removeDir(a)
      removeDir(b)
    for root in [a, b]:
      createDir(root / "usr" / "bin")
      createDir(root / "usr" / "share" / "empty")
      writeFile(root / "usr" / "bin" / "gemini", "launcher\n")
      writeFile(root / "usr" / "lib.js", "bundle\n")
    check treeContentHex(a / "usr") == treeContentHex(b / "usr")
    # Content, a rename and an empty directory each change the identity.
    let base = treeContentHex(a / "usr")
    writeFile(b / "usr" / "lib.js", "bundle v2\n")
    check treeContentHex(b / "usr") != base
    writeFile(b / "usr" / "lib.js", "bundle\n")
    check treeContentHex(b / "usr") == base
    moveFile(b / "usr" / "lib.js", b / "usr" / "lib2.js")
    check treeContentHex(b / "usr") != base
    moveFile(b / "usr" / "lib2.js", b / "usr" / "lib.js")
    removeDir(b / "usr" / "share" / "empty")
    check treeContentHex(b / "usr") != base

  test "P3.4: a tree's manifest answers what its disk would":
    let a = createTempDir("repro-pfp-manifest-", "")
    defer: removeDir(a)
    let tree = a / "usr"
    createDir(tree / "bin")
    createDir(tree / "share" / "empty")
    writeFile(tree / "bin" / "gemini", "launcher\n")
    writeFile(tree / "lib.js", "bundle\n")
    let entries = treeEntries(tree)
    # The manifest IS the tree identity...
    check treeDigestOf(entries) == treeContentHex(tree)
    # ...and a directory's membership, at the root and below it, reads the
    # same from the manifest as from the disk.
    check membershipHexOfNames(childNames(entries, "")) == membershipHex(tree)
    check membershipHexOfNames(childNames(entries, "share")) ==
      membershipHex(tree / "share")
    check membershipHexOfNames(childNames(entries, "share/empty")) ==
      membershipHex(tree / "share" / "empty")
    # A file's entry carries its content identity.
    for entry in entries:
      if entry.rel == "bin/gemini":
        check entry.kind == tekFile
        check entry.identity == fileContentHex(tree / "bin" / "gemini")
    let outs = portableOutputs(
      @[LogicalRoot(label: "p", path: a, kind: lrkTracked)], [tree])
    check outs.outputs[0].entries == entries

  test "P3.2: outputs are named logically and identified by content":
    let a = createTempDir("repro-pfp-out-", "")
    defer: removeDir(a)
    let project = checkout(a)
    createDir(project / "out" / "usr" / "bin")
    writeFile(project / "out" / "usr" / "bin" / "tool", "bytes\n")
    writeFile(project / "out" / "stamp", "done\n")
    let roots = @[LogicalRoot(label: "project", path: project,
      kind: lrkTracked)]
    let outs = portableOutputs(roots, [project / "out" / "stamp",
      project / "out" / "usr"])
    check outs.portable
    check outs.outputs.len == 2
    check outs.outputs[0].path == "project:out/stamp"      # sorted
    check not outs.outputs[0].directory
    check outs.outputs[0].digest == fileContentHex(project / "out" / "stamp")
    check outs.outputs[1].path == "project:out/usr"
    check outs.outputs[1].directory
    check outs.outputs[1].digest == treeContentHex(project / "out" / "usr")

  test "P3.2: an output outside every root, or missing, is not portable":
    let a = createTempDir("repro-pfp-outbad-", "")
    let stray = createTempDir("repro-pfp-outstray-", "")
    defer:
      removeDir(a)
      removeDir(stray)
    let project = checkout(a)
    writeFile(stray / "x", "x")
    let roots = @[LogicalRoot(label: "project", path: project,
      kind: lrkTracked)]
    let outside = portableOutputs(roots, [stray / "x"])
    check not outside.portable
    check "outside" in outside.reason
    let missing = portableOutputs(roots, [project / "never-written"])
    check not missing.portable
    check "does not exist" in missing.reason

  when defined(windows):
    test "Windows paths compare case- and separator-insensitively":
      let roots = @[LogicalRoot(label: "project", path: r"M:\m\dev\pkg",
        kind: lrkTracked)]
      let p = toLogicalPath(roots, "m:/M/Dev/pkg/Src/Main.c")
      check p.kind == lpkTracked
      check p.rel == "Src/Main.c"
      check logicalizeText(roots, r"-IM:\m\dev\pkg\include") ==
        "-I${project}/include"

  test "a tree's manifest includes entries whose full path passes MAX_PATH":
    # gemini-cli's test snapshots have names long enough that, under a
    # project, their full paths pass 260 characters. The walk used to skip
    # them silently, so the manifest missed files and no other walk of the
    # same tree reproduced its digest.
    let base = createTempDir("repro-long-tree-", "")
    defer: removeDir(extendedPath(base))
    let deep = base / "tree" / "a".repeat(100) / "b".repeat(100)
    let leaf = deep / ("c".repeat(80) & ".snap.svg")
    check leaf.len > 260
    createDir(extendedPath(deep))
    writeFile(extendedPath(leaf), "<svg/>")
    var names: seq[string] = @[]
    for entry in treeEntries(base / "tree"):
      if entry.kind == tekFile:
        names.add(entry.rel)
    check names.len == 1
    check names[0].endsWith(".snap.svg")
    check fileContentHex(leaf).len == 64

  test "a declared input the monitor only probed is bound by its content":
    ## Edge-Derived-Identities.md §3.3 (`rbpm-v2`): declared inputs are bound
    ## by content. Measured: an archive edge whose only observation of the
    ## object it archives was a probe got one portable key for two different
    ## objects.
    ## A probe of an UNDECLARED file keeps its kind-only identity (the
    ## control below), so this is the declaration's doing, not a blanket
    ## promotion of probes.
    let base = createTempDir("repro-declared-probe-", "")
    defer: removeDir(extendedPath(base))
    let project = base / "project"
    createDir(project / "obj")
    let obj = project / "obj" / "lib.o"
    let other = project / "obj" / "other.o"
    let roots = @[LogicalRoot(label: "project", path: project,
      kind: lrkTracked)]
    proc fp(): PortableFingerprint =
      computePortableFingerprint(roots, argv = @["ar", "rcs", "lib.a", obj],
        cwd = project, env = @[], declaredInputs = @[obj], reads = @[],
        probes = @[obj, other], enumerations = @[])
    writeFile(obj, "object-v1")
    writeFile(other, "undeclared-v1")
    let first = fp()
    check first.portable
    var declaredKind = pikProbe
    for input in first.inputs:
      if input.path == "project:obj/lib.o":
        declaredKind = input.kind
        check input.role == irDeclared
        check input.digest.startsWith("file:")
    check declaredKind == pikRead
    writeFile(obj, "object-v2")
    check fp().strongHex != first.strongHex
    # Control: the undeclared, probed file's content is not in the key.
    writeFile(obj, "object-v1")
    writeFile(other, "undeclared-v2")
    check fp().strongHex == first.strongHex
