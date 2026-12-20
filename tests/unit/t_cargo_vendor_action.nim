## The vendor-fetch action a from-source Rust recipe gets.
##
## One action materialises the whole dependency closure. The assertions
## below are about the properties that decide whether a build is genuinely
## offline and genuinely reproducible, each of which has a way of being
## quietly wrong:
##
## * every crate is verified on every run, not only when it was downloaded —
##   a cache entry corrupted in place is exactly what the check is for;
## * the vendor tree is rebuilt rather than updated, so a crate left by a
##   previous closure cannot satisfy a build the manifest no longer names;
## * both crates.io spellings are redirected, because leaving one live makes
##   an offline build into an offline build with an intermittent failure;
## * the manifest is an INPUT, so changing a pinned dependency re-runs the
##   step;
## * a missing manifest is refused at emission time, naming the file,
##   instead of producing an action that fails later inside cargo.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_core/cargo_lock
import repro_project_dsl
import repro_project_dsl/cargo_vendor

const SampleManifest = """# repro cargo vendor manifest v1
https://static.crates.io/crates/ansi_term/ansi_term-0.12.1.crate	d52a9bb7ec0cf484c551830a7ce27bd20d67eac647e1befb56b0be4ee39a55d2	ansi_term-0.12.1
https://static.crates.io/crates/camino/camino-1.1.9.crate	8b96ec4966b5813e2c0507c1f86115c8c5abaadc3980879c3424042a02fd1ad3	camino-1.1.9
"""

proc withRecipeRoot(manifest: string): string =
  ## A throwaway recipe root carrying `manifest` as its committed closure.
  result = createTempDir("repro-cargo-vendor-", "")
  if manifest.len > 0:
    writeFile(result / CargoVendorManifestName, manifest)

suite "cargo vendor action":
  test "a committed manifest is read back as the closure":
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    check plan.len == 2
    check plan[0].name == "ansi_term"
    check plan[1].directoryName == "camino-1.1.9"

  test "a missing manifest is refused at emission time, by name":
    # The alternative is an action that runs, finds nothing to vendor, and
    # hands cargo an empty directory — which fails much later with a
    # message about a missing crate rather than about a missing pin.
    let root = withRecipeRoot("")
    defer:
      try: removeDir(root) except CatchableError: discard
    var message = ""
    try:
      discard readVendorManifest(root)
    except CargoLockError as err:
      message = err.msg
    check message.contains(CargoVendorManifestName)
    check message.contains("pinned")

  test "the emitted action is one action for the whole closure":
    # Not one per crate: a five-hundred-crate closure would otherwise be
    # five hundred graph nodes whose only purpose is to land files in one
    # directory.
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    let act = emitCargoVendorAction(root, "justSource", plan,
      "ccpp-fetch-justSource", root / ".repro/fetch/abc.stamp")
    check act.id == "cargo-vendor-justSource"
    check act.pool == "fetch"
    # Non-cacheable for the reason the source fetch is: it reaches the
    # network and has no monitorable file-dependency evidence.
    check (not act.cacheable)
    check act.outputs == @[cargoVendorStampPath(root)]

  test "the action depends on the source fetch and on the manifest":
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    let fetchStamp = root / ".repro/fetch/abc.stamp"
    let act = emitCargoVendorAction(root, "justSource", plan,
      "ccpp-fetch-justSource", fetchStamp)
    # The fetch, because `.cargo/config.toml` is written into the extracted
    # source tree, which does not exist until the source is unpacked.
    check act.deps == @["ccpp-fetch-justSource"]
    # The manifest, because a changed pin has to re-run the step. Without
    # this the closure could move and the vendored tree would not.
    check cargoVendorManifestPath(root) in act.inputs
    check fetchStamp in act.inputs

  test "shell resolution is deferred to the declared tool identity":
    let root = withRecipeRoot(SampleManifest)
    defer: removeDir(root)
    let plan = readVendorManifest(root)
    let withHostPath = emitCargoVendorAction(root, "justSource", plan, "", "")
    let hadPath = existsEnv("PATH")
    let originalPath = getEnv("PATH")
    defer:
      if hadPath: putEnv("PATH", originalPath)
      else: delEnv("PATH")
    putEnv("PATH", "")
    let withoutHostPath = emitCargoVendorAction(root, "justSource", plan, "", "")
    check "sh" in withoutHostPath.toolIdentityRefs
    check withoutHostPath.call.arguments == withHostPath.call.arguments

  proc scriptOf(act: BuildActionDef): string =
    ## The shell body out of the action's encoded argv.
    ##
    ## ``inlineExecCall`` stores argv as one ``cliArgSeq`` positional whose
    ## encoded value carries the elements, so the script is found by looking
    ## for the loop rather than by indexing a plain seq.
    for argument in act.call.arguments:
      if argument.encodedValue.contains("while IFS="):
        return argument.encodedValue
    ""

  test "every crate is verified on every run":
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    let script = scriptOf(emitCargoVendorAction(root, "justSource", plan,
      "", ""))
    check script.len > 0
    # `sha256sum -c -` sits after the download-if-missing branch closes,
    # so a cached crate is checked too.
    let downloadEnd = script.find("fi; ")
    let verify = script.find("sha256sum -c -")
    check verify > downloadEnd
    check downloadEnd > 0

  test "the vendor tree is rebuilt, not updated":
    # A crate directory left by a previous closure would still satisfy
    # cargo, and the build would succeed against a dependency the manifest
    # no longer names.
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    let script = scriptOf(emitCargoVendorAction(root, "justSource", plan,
      "", ""))
    # One single-quoted word (SEC-866: the shared shellQuotePath).
    check script.contains("rm -rf '" & cargoVendorDir(root) & "'")

  test "the download cache survives a rebuild of the tree":
    # Wiping the unpacked tree must not mean re-downloading a closure the
    # machine already has; the two live in separate directories.
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    check not cargoVendorCacheDir(root).startsWith(cargoVendorDir(root))
    let plan = readVendorManifest(root)
    let script = scriptOf(emitCargoVendorAction(root, "justSource", plan,
      "", ""))
    check not script.contains("rm -rf \"" &
      cargoVendorCacheDir(root).replace('\\', '/') & "\"")

  test "the emitted cargo config redirects crates-io":
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    let script = scriptOf(emitCargoVendorAction(root, "justSource", plan,
      "", ""))
    check script.contains("[source.crates-io]")
    check script.contains("vendored-sources")
    # And NOT a second table keyed by the sparse-index URL: cargo refuses
    # a URL-keyed source table with no location of its own, so writing one
    # makes every build fail before it starts.
    check not script.contains("sparse+https://index.crates.io/")
    # Written beside the extracted source, because cargo searches upward
    # from the manifest directory it is building and the recipe root is
    # not on that path.
    check script.contains(cargoConfigDir(root).replace('\\', '/'))

  test "the loop reads the manifest from disk rather than carrying it":
    # The script has to stay a few hundred bytes whatever the closure's
    # size — a five-hundred-crate closure embedded in an argv exceeds what
    # CreateProcess accepts.
    let root = withRecipeRoot(SampleManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    let script = scriptOf(emitCargoVendorAction(root, "justSource", plan,
      "", ""))
    check not script.contains("ansi_term-0.12.1")
    check script.contains("done < '" & cargoVendorManifestPath(root) & "'")

  const GitManifest = "# repro cargo vendor manifest v2\n" &
    "https://static.crates.io/crates/camino/camino-1.1.9.crate\t" &
    "8b96ec4966b5813e2c0507c1f86115c8c5abaadc3980879c3424042a02fd1ad3\t" &
    "camino-1.1.9\n" &
    "git\tgit+https://github.com/dylanhart/ulid-rs?tag=v1.1.3#" &
    "a33a00f8dadbade0fd55b82ccb392589b7e3006d\t.\tulid-1.1.3\n"

  test "a cargo git source over plain http is refused when the edge is emitted":
    # SEC-866: a git dependency is pinned by its commit id alone, with no
    # content digest, so it must be fetched over https.
    let commit = repeat("a", 40)
    for (scheme, refused) in [("http", true), ("https", false)]:
      checkpoint scheme
      let root = withRecipeRoot("# repro cargo vendor manifest v2\n" &
        "git\tgit+" & scheme & "://x.invalid/r.git#" & commit &
        "\t.\tdemo-0.1.0\n")
      defer:
        try: removeDir(root) except CatchableError: discard
      let plan = readVendorManifest(root)
      var raised = false
      try:
        discard emitCargoVendorAction(root, "httpGit" & scheme, plan, "", "")
      except ValueError:
        raised = true
      check raised == refused

  test "a git line drives a clone-and-copy, and the config carries its source":
    # The single loop handles both kinds: a git line clones at the pinned
    # commit and copies the crate subtree; the config gets the git source
    # block cargo needs. Without either, an offline build reaches the network
    # for that crate and dies.
    let root = withRecipeRoot(GitManifest)
    defer:
      try: removeDir(root) except CatchableError: discard
    let plan = readVendorManifest(root)
    let act = emitCargoVendorAction(root, "gitSource", plan, "", "")
    let script = scriptOf(act)
    # The git branch: a clone at the commit and a copy of the subtree, with
    # the null-package checksum a git-vendored crate carries.
    check script.contains("git clone")
    check script.contains("checkout")
    check script.contains("\"package\":null")
    # The crates.io branch is still present in the same loop.
    check script.contains("sha256sum -c")
    # The tools the git branch needs are declared, so the store resolves
    # them rather than the host PATH.
    check "git" in act.toolIdentityRefs
    check "cp" in act.toolIdentityRefs
    # The config.toml the action writes carries the git source block, keyed
    # exactly as cargo spells it (no `#<commit>` fragment).
    check script.contains(
      "[source.\"git+https://github.com/dylanhart/ulid-rs?tag=v1.1.3\"]")
    check script.contains("tag = \"v1.1.3\"")

suite "a vendored git crate's nested sub-projects are pruned safely (SEC-975)":
  proc prune(crate: string): tuple[output: string, code: int] =
    let (o, c) = execCmdEx(quoteShellCommand(["sh", "-c",
      "set -e; " & cargoNestedPruneScript(shellQuotePath(crate))]))
    (o, c)

  proc newCrate(base: string): string =
    result = base / "vendor" / "crate-1.0.0"
    createDir(result / "src")
    writeFile(result / "Cargo.toml", "[package]\n")
    writeFile(result / "src" / "lib.rs", "")

  test "a name holding a newline and an absolute path is one name":
    # Mutant mS1 (the old read loop over find's output) turns this red.
    # A directory named `a` + newline, holding a copy of the sentinel's
    # absolute path, prints as two lines; the second names the sentinel.
    # Read as lines, that removed the sentinel's directory. Passed as one
    # argument, only the crate's own sub-project goes.
    let base = createTempDir("sec975-newline-", "")
    defer: removeDir(base)
    let crate = newCrate(base)
    let sentinel = base / "sentinel"
    createDir(sentinel)
    writeFile(sentinel / "keep", "k")
    writeFile(sentinel / "Cargo.toml", "")
    let trap = crate / "a\n" & sentinel
    createDir(trap)
    writeFile(trap / "Cargo.toml", "")
    let r = prune(crate)
    checkpoint r.output
    check r.code == 0
    check fileExists(sentinel / "keep")
    check fileExists(sentinel / "Cargo.toml")
    check fileExists(crate / "Cargo.toml")
    check fileExists(crate / "src" / "lib.rs")
    check not dirExists(trap)

  test "a crate's own nested sub-projects go, its root stays":
    let base = createTempDir("sec975-nested-", "")
    defer: removeDir(base)
    let crate = newCrate(base)
    createDir(crate / "examples" / "ex1" / "inner")
    writeFile(crate / "examples" / "ex1" / "Cargo.toml", "")
    writeFile(crate / "examples" / "ex1" / "inner" / "Cargo.toml", "")
    # A name that starts with '-' is a path, never an option.
    createDir(crate / "-rf")
    writeFile(crate / "-rf" / "Cargo.toml", "")
    let r = prune(crate)
    checkpoint r.output
    check r.code == 0
    check not dirExists(crate / "examples" / "ex1")
    check dirExists(crate / "examples")
    check not dirExists(crate / "-rf")
    check fileExists(crate / "Cargo.toml")
    check fileExists(crate / "src" / "lib.rs")

  test "a candidate inside one already removed is skipped, not refused":
    # Mutant mS3 (no skip for a vanished candidate) turns this red.
    # Whether `find` lists an outer sub-project before an inner one depends
    # on the directory's entry order, so the removal pass is driven here
    # with the outer one first: the inner one's directory is then gone, and
    # must be skipped (the first pass checked it), not fail the edge.
    let base = createTempDir("sec975-order-", "")
    defer: removeDir(base)
    let crate = newCrate(base)
    let outer = crate / "examples" / "ex1"
    createDir(outer / "inner")
    writeFile(outer / "Cargo.toml", "")
    writeFile(outer / "inner" / "Cargo.toml", "")
    let canonical = expandFilename(crate)
    let (o, c) = execCmdEx(quoteShellCommand(["sh", "-c", CargoPruneRemove, "sh",
      canonical, outer / "Cargo.toml", outer / "inner" / "Cargo.toml"]))
    checkpoint o
    check c == 0
    check not dirExists(outer)
    check fileExists(crate / "src" / "lib.rs")

  test "a linked directory in the crate fails the edge before anything goes":
    # Mutant mS2 (no link refusal) turns this red.
    # The link points outside, at a directory holding its own Cargo.toml.
    # The edge refuses, removes none of the crate's own sub-projects (the
    # check runs before the first removal), and the target is untouched.
    let base = createTempDir("sec975-link-", "")
    defer: removeDir(base)
    let crate = newCrate(base)
    createDir(crate / "examples" / "ex1")
    writeFile(crate / "examples" / "ex1" / "Cargo.toml", "")
    let outside = base / "outside"
    createDir(outside / "proj")
    writeFile(outside / "proj" / "Cargo.toml", "")
    writeFile(outside / "keep", "k")
    createSymlink(outside, crate / "linked")
    let r = prune(crate)
    checkpoint r.output
    check r.code != 0
    check "symbolic link" in r.output
    check fileExists(crate / "examples" / "ex1" / "Cargo.toml")
    check fileExists(outside / "keep")
    check fileExists(outside / "proj" / "Cargo.toml")

  proc checkPass(root: string; candidates: openArray[string]): tuple[output: string, code: int] =
    var argv = @["sh", "-c", CargoPruneCheck, "sh", root]
    for c in candidates: argv.add c
    let (o, c) = execCmdEx(quoteShellCommand(argv))
    (o, c)

  test "the check refuses a sibling crate and the crate root itself":
    # Mutant mS4 (any absolute path accepted instead of strictly below the
    # crate's directory) turns this red.
    let base = createTempDir("sec975-below-", "")
    defer: removeDir(base)
    let crate = newCrate(base)
    createDir(crate / "examples" / "ex1")
    writeFile(crate / "examples" / "ex1" / "Cargo.toml", "")
    let sibling = base / "vendor" / "crate-1.0.0-x" / "a"
    createDir(sibling)
    writeFile(sibling / "Cargo.toml", "")
    let root = expandFilename(crate)
    # CONTROL: a sub-project of the crate passes.
    check checkPass(root, [crate / "examples" / "ex1" / "Cargo.toml"]).code == 0
    # A directory that only starts with the crate's name is not below it.
    let s = checkPass(root, [sibling / "Cargo.toml"])
    check s.code != 0
    check "not strictly below" in s.output
    # The crate's own root is not below itself.
    let r = checkPass(root, [crate / "Cargo.toml"])
    check r.code != 0
    check "not strictly below" in r.output

  test "the check refuses to run without a crate directory":
    # Mutant mS6 (no guard on an empty crate directory) turns this red.
    let base = createTempDir("sec975-empty-", "")
    defer: removeDir(base)
    createDir(base / "any")
    writeFile(base / "any" / "Cargo.toml", "")
    let r = checkPass("", [base / "any" / "Cargo.toml"])
    check r.code != 0
    check "no crate directory" in r.output

  test "a batch with one bad candidate removes nothing":
    # Every candidate is checked before the first removal. A stand-in `find`
    # (which exits with an error unless it is given `-exec ... {}`)
    # first on PATH hands the edge a batch of one good and one bad
    # candidate, which a real tree cannot produce without a link.
    # Mutant mS5 (no first, check-only pass) turns this red: the good one
    # would be removed before the bad one is refused.
    let base = createTempDir("sec975-batch-", "")
    defer: removeDir(base)
    let crate = newCrate(base)
    let good = crate / "examples" / "ex1"
    createDir(good)
    writeFile(good / "Cargo.toml", "")
    let bad = base / "vendor" / "crate-1.0.0-x" / "a"
    createDir(bad)
    writeFile(bad / "Cargo.toml", "")
    let stub = base / "stub"
    createDir(stub)
    writeFile(base / "candidates", good / "Cargo.toml" & "\n" & bad / "Cargo.toml" & "\n")
    writeFile(stub / "find", "#!/usr/bin/env bash\n" &
      "for a; do [ \"$a\" = -type ] && exit 0; done\n" &
      "while [ $# -gt 0 ] && [ \"$1\" != -exec ]; do shift; done\n" &
      "[ $# -gt 0 ] || { echo 'stand-in find: no -exec' >&2; exit 2; }; shift\n" &
      "cmd=(); while [ $# -gt 0 ] && [ \"$1\" != '{}' ]; do cmd+=(\"$1\"); shift; done\n" &
      "[ $# -gt 0 ] || { echo 'stand-in find: no {} after -exec' >&2; exit 2; }\n" &
      "mapfile -t cands < \"$REPRO_TEST_CANDIDATES\"\n" &
      "exec \"${cmd[@]}\" \"${cands[@]}\"\n")
    setFilePermissions(stub / "find", {fpUserRead, fpUserWrite, fpUserExec})
    let (o, c) = execCmdEx(quoteShellCommand(["sh", "-c",
      "set -e; PATH=" & shellQuotePath(stub) & ":$PATH; " &
      "REPRO_TEST_CANDIDATES=" & shellQuotePath(base / "candidates") &
      "; export REPRO_TEST_CANDIDATES; " &
      cargoNestedPruneScript(shellQuotePath(crate))]))
    checkpoint o
    check c != 0
    check "not strictly below" in o
    check fileExists(good / "Cargo.toml")
    check fileExists(bad / "Cargo.toml")
