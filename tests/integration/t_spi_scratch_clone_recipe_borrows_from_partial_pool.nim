## The documented recipe for a hand-run clone that borrows from the blobless
## clones cache works, and the plain command it replaces does not.
##
## Doc under test: ``docs/agents/Scratch-Clones-From-The-Clones-Cache.md``,
## the supported way for a person or an agent to make a clone of their own
## outside a workspace that borrows from the host's clones cache. Reprobuild's
## own fetches in such clones are healed differently (a per-invocation
## promisor remote; ``t_spi_leaf_fetches_thin_pack_over_partial_pool``), but a
## hand-run ``git`` never gets that, so the doc is what has to be right.
##
## The failure. The clones cache is a ``blob:none`` partial clone. A plain
## ``git clone --reference <cache> <url> <dir>`` advertises the cache's
## commits as haves; upstream answers with a thin pack whose delta base is a
## blob the cache only promises, and the new clone, which has no promisor
## remote, dies in ``index-pack`` with "pack has N unresolved deltas".
## ``git submodule update --init --reference <cache>`` fails the same way.
##
## The recipe is not copied into this file. Each case reads the fenced
## ``sh`` block that follows a ``<!-- scratch-clone-recipe: NAME -->`` marker
## in the doc, substitutes the doc's ``$CACHE``/``$URL``/``$DIR``/
## ``$SUBMODULE_PATH`` placeholders, and runs each line as an argument vector.
## So the doc cannot drift from what was tested, and a doc without the
## recipe fails here.
##
## The fixture (as in ``t_spi_leaf_fetches_thin_pack_over_partial_pool``):
## upstream at commit one, a ``blob:none`` pool cloned from it, the pool
## fetches commit two (its big blob only promised), upstream moves on to
## commit three on the same big file. Upstream allows filters and any-SHA1
## wants, as GitHub does.
##
## Cases:
##
##   - ``plain_reference_clone_fails_with_unresolved_deltas`` — positive
##     control: the fixture reproduces the issue with the command the recipe
##     replaces.
##   - ``documented_clone_recipe_borrows_and_checks_out`` — the ``clone``
##     block succeeds; the clone is at upstream's tip with the big file's
##     content in the work tree, its alternates name the pool (it borrows:
##     the anti-vacuity check, a recipe that merely re-downloads would fail
##     it), it holds no commit the pool holds, ``git fsck
##     --connectivity-only`` is clean, and the pool's config, refs and packs
##     are unchanged. Upstream then moves to commit four and ``git pull`` in
##     the clone succeeds.
##   - ``documented_submodule_recipe_borrows_and_checks_out`` — a
##     superproject whose submodule is upstream. Positive control: the plain
##     ``submodule update --init --reference`` fails. The ``submodule`` block
##     in a second clone of the superproject succeeds, the submodule's work
##     tree is complete and its alternates name the pool.
##   - ``documented_detach_recipe_survives_losing_the_pool`` — a clone made
##     by the recipe, then the ``detach`` block, then the pool directory is
##     deleted: the full history still reads and the work tree is clean.
##     Positive control: an undetached twin cannot walk its history once the
##     pool is gone (git does not re-fetch a dropped commit, which is the
##     doc's reason for the detach step).
##
## No mocks: real ``git`` against real repositories over ``file://``.
## Hermetic: one ``createTempDir`` root per case, a private
## ``GIT_CONFIG_GLOBAL``, every program started from an argument vector with
## an explicit environment table. Skip rules: ``git`` missing on PATH; the
## detach case on Windows, whose documented second step is the POSIX ``rm``.

import std/[algorithm, os, osproc, strtabs, strutils, tempfiles,
            unittest]
import repro_core/process_streams
import repro_test_support/reasoned_skip

const
  DocPath = currentSourcePath().parentDir.parentDir.parentDir / "docs" /
    "agents" / "Scratch-Clones-From-The-Clones-Cache.md"
  GlobalConfig = """
[user]
  name = SPI Tester
  email = tester@example.invalid
[init]
  defaultBranch = main
[protocol "file"]
  allow = always
"""

type Fixture = object
  root, up, url, pool: string
  env: StringTableRef

proc run(f: Fixture; cwd: string; args: openArray[string];
         noLazy = false): tuple[code: int; output: string] =
  ## Start ``args[0]`` from PATH with ``args[1..]``, in ``cwd``, under the
  ## fixture's environment; stderr is merged into the output.
  let env = newStringTable(modeCaseSensitive)
  for k, v in f.env:
    env[k] = v
  if noLazy:
    env["GIT_NO_LAZY_FETCH"] = "1"
  let p = startProcess(args[0], workingDir = cwd, args = args[1 .. ^1],
    env = env, options = {poUsePath, poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  (code: code, output: output.strip())

proc git(f: Fixture; cwd: string; args: varargs[string]): tuple[code: int;
                                                               output: string] =
  f.run(cwd, @["git"] & @args)

proc must(f: Fixture; cwd: string; args: varargs[string]): string =
  let res = f.git(cwd, args)
  if res.code != 0:
    checkpoint("git " & args.join(" ") & " in " & cwd & " failed: " &
      res.output)
  doAssert res.code == 0, "fixture git command failed: " & args.join(" ")
  res.output

proc has(f: Fixture; repo, id: string): bool =
  f.run(repo, ["git", "cat-file", "-e", id], noLazy = true).code == 0

proc bigFile(extra: string): string =
  ## Large enough that git deltas the next version against this one.
  for i in 1 .. 20000:
    result.add("line " & $i & " " & $(i * 7919 mod 104729) & "\n")
  result.add(extra)

proc commitBig(f: Fixture; body, message: string) =
  writeFile(f.up / "big.txt", body)
  discard f.must(f.up, "add", "big.txt")
  discard f.must(f.up, "commit", "-q", "-m", message)

proc setUp(prefix: string): Fixture =
  result.root = createTempDir(prefix, "")
  result.up = result.root / "up"
  result.url = "file://" & result.up
  result.pool = result.root / "cache" / "up.git"
  writeFile(result.root / "gitconfig", GlobalConfig)
  result.env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if not k.startsWith("GIT_"):
      result.env[k] = v
  result.env["GIT_CONFIG_GLOBAL"] = result.root / "gitconfig"
  result.env["GIT_CONFIG_NOSYSTEM"] = "1"
  createDir(result.up)
  discard result.must(result.up, "init", "-q")
  discard result.must(result.up, "config", "uploadpack.allowFilter", "true")
  discard result.must(result.up, "config", "uploadpack.allowAnySHA1InWant",
    "true")
  result.commitBig(bigFile(""), "one")
  createDir(result.pool.parentDir)
  discard result.must(result.root, "clone", "-q", "--bare", "--no-local",
    "--filter=blob:none", result.url, result.pool)
  discard result.must(result.pool, "config", "remote.origin.fetch",
    "+refs/heads/*:refs/heads/*")
  result.commitBig(bigFile("extra\n"), "two")
  discard result.must(result.pool, "fetch", "-q", "origin")
  let two = result.must(result.up, "rev-parse", "HEAD")
  # Premise: the pool names commit two but only promises its big blob.
  doAssert result.has(result.pool, two)
  doAssert not result.has(result.pool,
    result.must(result.up, "rev-parse", "HEAD:big.txt"))
  result.commitBig(bigFile("extra\nmore\n"), "three")

proc recipe(name: string): seq[seq[string]] =
  ## The argument vectors of the doc's ``scratch-clone-recipe: <name>``
  ## block, one per line, with the placeholders still in them.
  let marker = "<!-- scratch-clone-recipe: " & name & " -->"
  let lines = readFile(DocPath).splitLines()
  var i = 0
  while i < lines.len and lines[i].strip() != marker:
    inc i
  doAssert i < lines.len, "no '" & marker & "' in " & DocPath
  inc i
  doAssert i < lines.len and lines[i].strip() == "```sh",
    "the '" & name & "' marker is not followed by a ```sh block"
  inc i
  while i < lines.len and lines[i].strip() != "```":
    if lines[i].strip().len > 0:
      result.add(parseCmdLine(lines[i].strip()))
    inc i
  doAssert result.len > 0, "the '" & name & "' block is empty"

proc runRecipe(f: Fixture; name: string;
               vars: openArray[(string, string)]): tuple[code: int;
                                                        output: string] =
  ## Run the doc's block ``name`` with its placeholders bound to ``vars``,
  ## stopping at the first failing line.
  for argv in recipe(name):
    var bound: seq[string]
    for arg in argv:
      var a = arg
      for (k, v) in vars:
        a = a.replace("$" & k, v)
      doAssert '$' notin a, "unbound placeholder in '" & arg & "'"
      bound.add(a)
    result = f.run(f.root, bound)
    if result.code != 0:
      checkpoint(bound.join(" ") & " failed: " & result.output)
      return

proc poolState(f: Fixture): string =
  ## Config, refs and pack names: what borrowing must leave alone.
  result = readFile(f.pool / "config") & "\n--refs--\n" &
    f.must(f.pool, "for-each-ref") & "\n--packs--\n"
  var packs: seq[string]
  for kind, p in walkDir(f.pool / "objects" / "pack"):
    packs.add(p.lastPathPart)
  packs.sort()
  result.add(packs.join("\n"))

proc alternatesNamePool(f: Fixture; gitDir: string): bool =
  let alt = gitDir / "objects" / "info" / "alternates"
  fileExists(alt) and
    sameFile(readFile(alt).strip().splitLines()[0], f.pool / "objects")

proc checkCheckedOut(f: Fixture; clone: string) =
  check f.must(clone, "rev-parse", "HEAD") == f.must(f.up, "rev-parse", "HEAD")
  check readFile(clone / "big.txt") == bigFile("extra\nmore\n")
  check f.git(clone, "status", "--porcelain").output == ""

suite "SPI: hand-run scratch clones of a blobless pool follow the documented recipe":

  test "plain_reference_clone_fails_with_unresolved_deltas":
    if findExe("git").len == 0:
      skip("needs git on PATH")
    else:
      let f = setUp("repro-spi-scratch-plain-")
      defer: removeDir(f.root)
      let res = f.git(f.root, "clone", "--reference", f.pool, f.url,
        f.root / "plain")
      checkpoint(res.output)
      check res.code != 0
      check "unresolved delta" in res.output

  test "documented_clone_recipe_borrows_and_checks_out":
    if findExe("git").len == 0:
      skip("needs git on PATH")
    else:
      let f = setUp("repro-spi-scratch-clone-")
      defer: removeDir(f.root)
      let before = f.poolState()
      let dir = f.root / "scratch"
      let res = f.runRecipe("clone",
        {"CACHE": f.pool, "URL": f.url, "DIR": dir})
      check res.code == 0
      if res.code == 0:
        f.checkCheckedOut(dir)
        check f.alternatesNamePool(dir / ".git")
        # It borrows: commit two is read from the pool, not stored locally.
        let two = f.must(f.up, "rev-parse", "HEAD~1")
        check f.has(dir, two)
        removeFile(dir / ".git" / "objects" / "info" / "alternates")
        check not f.has(dir, two)
        writeFile(dir / ".git" / "objects" / "info" / "alternates",
          f.pool / "objects" & "\n")
        check f.git(dir, "fsck", "--connectivity-only").code == 0
        check f.poolState() == before
        # Later fetches work as usual.
        f.commitBig(bigFile("extra\nmore\nfour\n"), "four")
        let pull = f.git(dir, "pull", "-q")
        checkpoint(pull.output)
        check pull.code == 0
        check f.must(dir, "rev-parse", "HEAD") ==
          f.must(f.up, "rev-parse", "HEAD")
        check readFile(dir / "big.txt") == bigFile("extra\nmore\nfour\n")

  test "documented_submodule_recipe_borrows_and_checks_out":
    if findExe("git").len == 0:
      skip("needs git on PATH")
    else:
      let f = setUp("repro-spi-scratch-sub-")
      defer: removeDir(f.root)
      let sup = f.root / "sup"
      createDir(sup)
      discard f.must(sup, "init", "-q")
      discard f.must(sup, "submodule", "-q", "add", f.url, "sub")
      discard f.must(sup, "commit", "-q", "-m", "add sub")
      let supUrl = "file://" & sup
      # Positive control: the plain command fails.
      discard f.must(f.root, "clone", "-q", supUrl, f.root / "plain-sup")
      let plain = f.git(f.root / "plain-sup", "submodule", "update", "--init",
        "--reference", f.pool, "sub")
      checkpoint(plain.output)
      check plain.code != 0
      check "unresolved delta" in plain.output
      # The recipe.
      let dir = f.root / "scratch-sup"
      discard f.must(f.root, "clone", "-q", supUrl, dir)
      let res = f.runRecipe("submodule",
        {"CACHE": f.pool, "DIR": dir, "SUBMODULE_PATH": "sub"})
      check res.code == 0
      if res.code == 0:
        f.checkCheckedOut(dir / "sub")
        check f.alternatesNamePool(dir / ".git" / "modules" / "sub")

  test "documented_detach_recipe_survives_losing_the_pool":
    if findExe("git").len == 0:
      skip("needs git on PATH")
    elif defined(windows):
      skip("the documented detach step runs the POSIX rm")
    else:
      let f = setUp("repro-spi-scratch-detach-")
      defer: removeDir(f.root)
      let kept = f.root / "kept"
      let twin = f.root / "twin"
      for dir in [kept, twin]:
        let res = f.runRecipe("clone",
          {"CACHE": f.pool, "URL": f.url, "DIR": dir})
        doAssert res.code == 0, res.output
      let res = f.runRecipe("detach", {"DIR": kept})
      check res.code == 0
      check not fileExists(kept / ".git" / "objects" / "info" / "alternates")
      removeDir(f.pool)
      # Positive control: the undetached twin has lost its history.
      check f.git(twin, "log", "--format=%s").code != 0
      let log = f.git(kept, "log", "--format=%s")
      checkpoint(log.output)
      check log.code == 0
      check log.output.splitLines() == @["three", "two", "one"]
      check f.git(kept, "status", "--porcelain").output == ""
