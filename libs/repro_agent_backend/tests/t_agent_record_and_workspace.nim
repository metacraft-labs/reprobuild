## ReproOS-Agent-Harbor-Integration M3 deliverables 1, 2 and 4: what the
## ownership record and the workspace promise beyond resolving and copying.
## The recipe tree digest is the documented manifest of the definition files
## (and of nothing outside them); the record names the receipt, the lock
## identity and the home generations that hold the prefix, and refuses a
## prefix another adapter realized; the workspace's git ignores the user's
## configuration and environment, commits with a fixed identity and date,
## and its diff carries created files under their own names.
##
## Real store, real install-mirror publish, real git. Nothing is mocked.

import std/[algorithm, os, osproc, sequtils, strutils, tempfiles, unittest]

import blake3 except toHex
import repro_local_store
import repro_project_dsl/install_mirror_publish
import repro_agent_backend

proc publishRecipe(catalog, store, pkg, version, binBody: string): string =
  ## Lay out a recipe and its install tree, then publish the tree the way
  ## a recipe's install action does. Returns the installed executable.
  createDir(catalog / pkg / "src")
  writeFile(catalog / pkg / "repro.nim", "## recipe of " & pkg & "\n")
  writeFile(catalog / pkg / "src" / "main.c",
            "int main(void) { return 0; }\n")
  let tree = catalog / pkg / "build" / ("install-" & version)
  createDir(tree / "bin")
  writeFile(tree / "bin" / pkg, binBody)
  setFilePermissions(tree / "bin" / pkg, {fpUserRead, fpUserWrite, fpUserExec})
  let r = publishInstallMirrorToStore(catalog, pkg, version, tree, store)
  r.absolutePath / "bin" / pkg

proc scrubTree(dir: string) =
  ## Published prefixes are read-only by design; restore write access
  ## before deleting the scratch tree.
  discard execCmd("chmod -R u+w " & quoteShell(dir))
  removeDir(dir)

proc hexText(d: openArray[byte]): string =
  for x in d:
    result.add toHex(int(x), 2).toLowerAscii

suite "M3 — the recipe tree digest":
  let tmp = createTempDir("agent-tree-", "")

  test "it is the documented manifest of path, kind and contents":
    createDir(tmp / "one")
    writeFile(tmp / "one" / "repro.nim", "x")
    let manifest = "reproos.agent.recipe-tree.v1\n" &
      "repro.nim\tfile\t" & hexText(blake3.digest("x")) & "\n"
    check recipeTreeDigest(tmp / "one") == hexText(blake3.digest(manifest))

  test "definition files are listed sorted, without .repro/ and build/":
    createDir(tmp / "many" / ".repro" / "output")
    createDir(tmp / "many" / "build")
    for name in ["zeta.c", "alpha.c", "mid.c", "beta.c", "omega.c", "gamma.c",
                 "delta.c", "repro.nim"]:
      writeFile(tmp / "many" / name, name)
    writeFile(tmp / "many" / ".repro" / "output" / "state", "x")
    writeFile(tmp / "many" / "build" / "junk.o", "x")
    let files = recipeFiles(tmp / "many")
    check files == files.sorted()
    check files.len == 8
    check files.allIt(not it.startsWith(".repro") and not it.startsWith("build"))
    let before = recipeTreeDigest(tmp / "many")
    writeFile(tmp / "many" / ".repro" / "output" / "state", "changed")
    check recipeTreeDigest(tmp / "many") == before

  test "the executable bit is part of a file's identity":
    createDir(tmp / "exec")
    writeFile(tmp / "exec" / "gen.sh", "#!/bin/sh\n")
    let plain = recipeTreeDigest(tmp / "exec")
    setFilePermissions(tmp / "exec" / "gen.sh",
                       {fpUserRead, fpUserWrite, fpUserExec})
    check recipeTreeDigest(tmp / "exec") != plain

  test "a symlink contributes its target text, never what lies outside":
    createDir(tmp / "linked")
    writeFile(tmp / "outside.txt", "one")
    createSymlink(tmp / "outside.txt", tmp / "linked" / "data.txt")
    let before = recipeTreeDigest(tmp / "linked")
    writeFile(tmp / "outside.txt", "two")
    check recipeTreeDigest(tmp / "linked") == before

  scrubTree(tmp)

suite "M3 — the ownership record":
  let tmp = createTempDir("agent-rec-", "")
  let catalog = tmp / "catalog"
  let store = tmp / "store"
  let hello = publishRecipe(catalog, store, "hello", "1.0", "#!/bin/sh\necho hello\n")

  test "the record binds the receipt and the lock identity":
    let r = resolveOwnership(store, @[catalog], hello)
    var s = openStore(store)
    let owner = s.prefixOwningPath(hello)
    s.close()
    check owner.found
    check r.receiptDigest == hexText(owner.row.receiptDigest)
    check r.lockIdentity == "install-mirror:hello:1.0"
    check r.prefixId.len == 64

  test "the home generations that hold the prefix are named":
    var s = openStore(store)
    let owner = s.prefixOwningPath(hello)
    s.registerRoot("home-gen-1", rkProfile)
    s.attachPrefixToRoot("home-gen-1", owner.row.prefixId)
    s.close()
    check resolveOwnership(store, @[catalog], hello).homeGenerations ==
      @["home-gen-1"]

  test "a recipe reached through a symlink in the catalog resolves":
    createDir(tmp / "linked-catalog")
    createSymlink(catalog / "hello", tmp / "linked-catalog" / "hello")
    let r = resolveOwnership(store, @[tmp / "linked-catalog"], hello)
    check r.recipeName == "hello"
    check r.recipeDir == tmp / "linked-catalog" / "hello"

  test "a prefix another adapter realized has no recipe to modify":
    createDir(tmp / "nix-tree" / "bin")
    writeFile(tmp / "nix-tree" / "bin" / "tool", "#!/bin/sh\n")
    var s = openStore(store)
    let realized = s.realizeDirectoryAsPrefix(tmp / "nix-tree",
      StoreReceiptHint(adapter: "nix", packageName: "tool", version: "1",
                       lockIdentity: "nix:tool:1"))
    s.close()
    try:
      discard resolveOwnership(store, @[catalog],
                               realized.absolutePath / "bin" / "tool")
      check false
    except OwnershipError as e:
      check e.reason == "not-from-source"

  scrubTree(tmp)

suite "M3 — the workspace git is hermetic and complete":
  let tmp = createTempDir("agent-git-", "")
  let catalog = tmp / "catalog"
  let store = tmp / "store"
  let bin = publishRecipe(catalog, store, "hello", "1.0", "#!/bin/sh\necho hello\n")
  createDir(catalog / "hello" / "tools")
  writeFile(catalog / "hello" / "tools" / "gen.sh", "#!/bin/sh\n")
  setFilePermissions(catalog / "hello" / "tools" / "gen.sh",
                     {fpUserRead, fpUserWrite, fpUserExec})
  let rec = resolveOwnership(store, @[catalog], bin)

  test "the base commit has the fixed identity and date":
    let co = createCheckout(rec, tmp / "ws-id", storeRoot = store)
    check git(co.root, ["log", "-1", "--format=%an <%ae> %aI|%cn <%ce> %cI",
                        BaseTag]).strip ==
      "ReproOS <agent@reproos.invalid> 2000-01-01T00:00:00+00:00|" &
      "ReproOS <agent@reproos.invalid> 2000-01-01T00:00:00+00:00"

  test "the user's git configuration and GIT_* environment do not apply":
    let savedHome = getEnv("HOME")
    let savedXdg = getEnv("XDG_CONFIG_HOME")
    createDir(tmp / "home")
    writeFile(tmp / "home" / ".gitconfig", "[diff]\n\tnoprefix = true\n")
    putEnv("HOME", tmp / "home")
    putEnv("XDG_CONFIG_HOME", tmp / "home" / ".config")
    putEnv("GIT_DIR", tmp / "elsewhere.git")
    defer:
      putEnv("HOME", savedHome)
      if savedXdg.len > 0: putEnv("XDG_CONFIG_HOME", savedXdg)
      else: delEnv("XDG_CONFIG_HOME")
      delEnv("GIT_DIR")
    let co = createCheckout(rec, tmp / "ws-env", storeRoot = store)
    check dirExists(co.root / ".git")
    check not dirExists(tmp / "elsewhere.git")
    writeFile(co.packageDir / "src" / "main.c", "int main(void) { return 1; }\n")
    check "--- a/hello/src/main.c" in diffAgainstBase(co.root)

  test "the executable bit survives the checkout":
    let co = createCheckout(rec, tmp / "ws-exec", storeRoot = store)
    check fpUserExec in getFilePermissions(co.packageDir / "tools" / "gen.sh")

  test "the workspace records what it was checked out from":
    let co = createCheckout(rec, tmp / "ws-own", storeRoot = store)
    let own = readFile(co.root / OwnershipFile)
    check "package=hello\n" in own
    check "recipe=hello\n" in own
    check ("recipe-tree=" & rec.recipeTreeDigest & "\n") in own
    check own.count("pending=") == PendingFacts.len

  test "created files are in the diff; build state and renames are not":
    let co = createCheckout(rec, tmp / "ws-new", storeRoot = store)
    writeFile(co.packageDir / "src" / "extra.c", "int extra;\n")
    createDir(co.packageDir / ".repro" / "output")
    writeFile(co.packageDir / ".repro" / "output" / "state", "x")
    moveFile(co.packageDir / "repro.nim", co.packageDir / "renamed.nim")
    let d = diffAgainstBase(co.root)
    check "+++ b/hello/src/extra.c" in d
    check ".repro" notin d
    check "rename from" notin d
    check "--- a/hello/repro.nim" in d
    check "+++ b/hello/renamed.nim" in d

  test "a directory that is not a workspace is an error, not an empty diff":
    createDir(tmp / "plain")
    expect CheckoutError:
      discard diffAgainstBase(tmp / "plain")

  test "a recipe at the store root is refused as inside the store":
    var atStore = rec
    atStore.recipeDir = store
    try:
      discard createCheckout(atStore, tmp / "ws-at-store", storeRoot = store)
      check false
    except CheckoutError as e:
      check "inside the store" in e.msg
    var inStore = rec
    inStore.recipeDir = rec.prefixPath
    try:
      discard createCheckout(inStore, tmp / "ws-in-store", storeRoot = store)
      check false
    except CheckoutError as e:
      check "inside the store" in e.msg

  test "a catalog beside the store, sharing its name prefix, is not inside it":
    let near = tmp / "store-catalog"
    let nearBin = publishRecipe(near, store, "near", "1.0", "#!/bin/sh\n")
    let nearRec = resolveOwnership(store, @[near], nearBin)
    let co = createCheckout(nearRec, tmp / "ws-near", storeRoot = store)
    check co.baseCommit.len == 40

  scrubTree(tmp)
