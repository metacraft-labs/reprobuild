## FUP-M — ``repro lock refresh`` folds a recipe's declared ``uses:`` SIBLING
## PRODUCER edges into the committed lock's ``deps``.
##
## Regression for the bug FUP-J discovered: refresh built ``deps`` purely from
## develop-mode DISCOVERY (nested ``deps/…`` + ``.repro/develop-overrides.toml``)
## and IGNORED the recipe's ``uses:`` producer selectors. A consumer whose only
## cross-repo edge is a ``uses: "<sibling>"`` (no override entry, no nested
## checkout) therefore refreshed to a SELF-ONLY lock — the solver resolved the
## sibling into ``packages`` but the unified ``deps`` set dropped it, so a
## lock-only build could not resolve the producer graph.
##
## Fixture (built ``./build/bin/repro``, black-box):
##
##   <scratch>/
##     producer/                  a SIBLING producer — its own git repo
##       repro.nim                declares ``library producer`` (a uses: target)
##     consumer/                  the workspace repo (its own git repo)
##       repro.nim                ``uses: "nim >=2.0"`` + ``uses: "producer"``
##       repro.lock               written by ``repro lock refresh``
##   (NO ``.repro/develop-overrides.toml`` — the ONLY edge to the sibling is the
##    recipe's ``uses: "producer"`` declaration, so this exercises the uses:
##    producer fold specifically, NOT the develop-override discovery path.)
##
## Asserts:
##   1. After ``repro lock refresh``, the committed lock carries the sibling
##      producer as a first-class ``deps`` entry: ``path = "../producer"`` with
##      VCS coordinates (``coord_kind = "vcs"`` + the sibling's HEAD ``revision``)
##      AND a self-describing ``integrity`` multihash.
##   2. The root consumer dep gains a ``depends`` edge onto ``producer``.
##   3. A toolchain ``uses:`` that names NO on-disk sibling (``nim``) is NOT
##      locked as a dep — only genuine cross-repo source siblings become deps.
##   4. No ``.repro/develop-overrides.toml`` is present, proving (1) came from
##      the ``uses:`` fold and not the override discovery path.
##
## Falsifiability: on the pre-fix code (``lockedDepsForWorkspace`` ignoring the
## recipe's ``uses:`` selectors) the lock is self-only — ``path = "../producer"``
## is absent and the root ``depends`` edge is empty, so (1) and (2) FAIL.
##
## Hermetic: every git repo lives in a fresh tempdir; nothing touches $HOME.
## Skip rule: ``git`` missing on PATH, or repro unbuilt.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, unittest]
import repro_lock

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  ## The reprobuild checkout root, resolved from THIS SOURCE FILE's path
  ## rather than from the process working directory.
  ##
  ## The previous spelling (``"./build/bin/" & addFileExt("repro", ExeExt)``)
  ## made the working directory an unstated fixture input: from the repo root
  ## the case ran, from any other directory ``fileExists`` was false and it
  ## SKIPPED, and from a scratch directory that happened to carry a staged
  ## ``build/bin/repro`` it ran against THAT binary and reported failures that
  ## read as product refusals. ``currentSourcePath()`` is absolute on both
  ## platforms, so this constant is the same from every cwd.
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

const producerRecipe = """
import repro_project_dsl

package producer:
  library producer
  build:
    discard aggregate("producer-aggregate", actions = @[])
"""

const consumerRecipe = """
import repro_project_dsl

package consumer:
  defaultToolProvisioning "path"
  uses:
    "nim >=2.0"
    "producer"
  build:
    discard aggregate("consumer-aggregate", actions = @[])
"""

const resourceProducerRecipe = staticRead("../prodres5a/repro.nim") & """

package constraintCarrier:
  uses:
    "nim >=2.2 <3.0"
"""

const resourceConsumerRecipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package consumer:
  defaultToolProvisioning "$mode"
  uses:
    "nim"
    "producer"
    "sh"
  build:
    discard shell(command = "exit 93", extraOutputs = @["must-not-build"],
      actionId = "consumer.must-not-build")

static:
  doAssert not declared(containerDriver)
"""

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc git(gitBin, repo, rest: string): tuple[code: int; output: string] =
  run(q(gitBin) & " -C " & q(repo) & " " & rest)

proc initRepo(gitBin, dir: string) =
  check git(gitBin, "", "init -q -b main " & q(dir)).code == 0
  check git(gitBin, dir, "config user.email t@example.invalid").code == 0
  check git(gitBin, dir, "config user.name Tester").code == 0
  # Every sibling pin needs fetch coordinates; the real local repository
  # itself is a fetchable origin for this hermetic fixture.
  check git(gitBin, dir, "remote add origin " & q(dir)).code == 0

suite "FUP-M: lock refresh folds uses: sibling producer deps":

  test "t_lock_refresh_folds_uses_sibling_producer_deps":
    let gitBin = findExe("git")
    if gitBin.len == 0 or not fileExists(reproBinary):
      skip()
    else:
      let scratch = getTempDir() / "fupm-uses-sibling-" & $getCurrentProcessId()
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)

      # ---- The SIBLING producer, one level up: its own git repo carrying a
      # reprobuild project that declares a ``library`` (a uses: target).
      let producer = scratch / "producer"
      createDir(producer)
      initRepo(gitBin, producer)
      # A lock never records a local path as a sibling's fetch URL
      # (reprobuild `870858ea2`), so the sibling names a published-style
      # remote, as the consumer below does; it is never fetched.
      check git(gitBin, producer,
        "remote set-url origin https://example.invalid/acme/producer.git").code == 0
      writeFile(producer / "repro.nim", producerRecipe)
      check git(gitBin, producer, "add repro.nim").code == 0
      check git(gitBin, producer, "commit -q -m producer").code == 0

      # ---- The consumer workspace repo. Its ONLY edge to the sibling is the
      # recipe's ``uses: "producer"`` — there is NO develop-override file.
      # The checkout basename intentionally differs from its origin repository
      # name. A committed lock must remain stable when the same repository is
      # cloned into another directory.
      let consumer = scratch / "consumer-checkout"
      createDir(consumer)
      initRepo(gitBin, consumer)
      check git(gitBin, consumer,
        "remote set-url origin https://example.invalid/acme/consumer.git").code == 0
      writeFile(consumer / "repro.nim", consumerRecipe)
      check git(gitBin, consumer, "add repro.nim").code == 0
      check git(gitBin, consumer, "commit -q -m consumer").code == 0

      # Precondition (4): no override file — the uses: edge is the only path.
      check not fileExists(consumer / ".repro" / "develop-overrides.toml")

      # ---- refresh the lock: it must fold the uses: sibling into `deps`. ----
      let refresh = run(reproBinary & " lock refresh " & q(consumer))
      checkpoint("refresh exit=" & $refresh.code)
      checkpoint(refresh.output)
      check refresh.code == 0
      check fileExists(consumer / "repro.lock")
      let lockBody = readFile(consumer / "repro.lock")

      check "name = \"consumer\", self = \"true\"" in lockBody
      check "name = \"consumer-checkout\", self = \"true\"" notin lockBody

      # (1) The sibling producer is a first-class locked dep, recorded by NAME
      # (a lock records no checkout path), with VCS coordinates (kind +
      # revision) + a self-describing integrity.
      check "{ name = \"producer\", coord_kind = \"vcs\"" in lockBody
      check "path =" notin lockBody
      check "coord_kind = \"vcs\"" in lockBody
      let producerSha = git(gitBin, producer, "rev-parse HEAD").output.strip()
      check producerSha in lockBody              # the sibling revision is pinned
      check "integrity = \"git-" in lockBody     # self-describing VCS integrity

      # (2) The root consumer repo depends on the producer.
      check "depends = \"producer\"" in lockBody or
            "depends = \"producer," in lockBody or
            ",producer\"" in lockBody or ",producer," in lockBody

      # (3) The toolchain ``uses: "nim"`` is NOT folded as a dep — no ``nim``
      # sibling exists, so only genuine cross-repo source siblings are locked.
      check "{ name = \"nim\", coord_kind = \"vcs\"" notin lockBody

  test "t_lock_refresh_folds_resource_provider_constraints_without_a_build_block":
    let gitBin = findExe("git")
    require gitBin.len > 0
    require fileExists(reproBinary)
    let scratch = getTempDir() / ("resource-lock-" & $getCurrentProcessId())
    removeDir(scratch)
    createDir(scratch)
    defer: removeDir(scratch)
    let producer = scratch / "producer"
    let consumer = scratch / "consumer"
    let hadSourceRoot = existsEnv("REPRO_FROM_SOURCE_ROOT")
    let sourceRoot = getEnv("REPRO_FROM_SOURCE_ROOT")
    putEnv("REPRO_FROM_SOURCE_ROOT", scratch / "empty-source-catalog")
    defer:
      if hadSourceRoot: putEnv("REPRO_FROM_SOURCE_ROOT", sourceRoot)
      else: delEnv("REPRO_FROM_SOURCE_ROOT")
    for repo in [producer, consumer]:
      createDir(repo)
      initRepo(gitBin, repo)
    writeFile(producer / "repro.nim", resourceProducerRecipe)
    require git(gitBin, producer, "add repro.nim").code == 0
    require git(gitBin, producer, "commit -q -m resource").code == 0

    for mode in ["path", "from-source"]:
      checkpoint("provisioning mode=" & mode)
      if mode == "from-source":
        let leaf = scratch / "leaf"
        createDir(leaf)
        initRepo(gitBin, leaf)
        writeFile(leaf / "repro.nim", resourceProducerRecipe
          .replace("gosti.container", "leaf.instance")
          .replace("wrapper: container", "wrapper: instance")
          .replace("prodres5a", "leafProducer")
          .replace("constraintCarrier", "leafConstraints")
          .replace(">=2.2", ">=2.4"))
        require git(gitBin, leaf, "add repro.nim").code == 0
        require git(gitBin, leaf, "commit -q -m leaf").code == 0
        writeFile(producer / "repro.nim", resourceProducerRecipe & "    \"leaf\"\n")
        require git(gitBin, producer, "add repro.nim").code == 0
        require git(gitBin, producer, "commit -q -m transitive").code == 0
      writeFile(consumer / "repro.nim", resourceConsumerRecipe.replace("$mode", mode))
      require git(gitBin, consumer, "add repro.nim").code == 0
      require git(gitBin, consumer, "commit -q -m consumer").code == 0
      let refresh = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint(refresh.output)
      require refresh.code == 0
      let lockPath = consumer / "repro.lock"
      let before = readFile(lockPath)
      var nimVersion = ""
      for pkg in parseSolvedGraphLock(before).packages:
        if pkg.name == "nim": nimVersion = pkg.version
      check nimVersion == (if mode == "path": "2.2.0" else: "2.4.0")
      check not fileExists(consumer / "must-not-build")
      check not dirExists(producer / ".repro/output")
      check not dirExists(scratch / "leaf/.repro/output")

      let warm = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint(warm.output)
      require warm.code == 0
      check readFile(lockPath) == before
      let validated = run(q(reproBinary) & " lock validate " & q(consumer))
      checkpoint(validated.output)
      check validated.code == 0

  # A ``uses:`` back-edge to the root project. The root ``consumer`` uses ``producer``, and ``producer`` uses
  # ``consumer`` back. The refresh runs in a SECOND checkout of ``consumer``
  # (a linked worktree, or an independent clone of the same repository),
  # whose recipe has moved on: it now needs ``nim >=2.4``. The directory
  # beside ``producer`` named ``consumer`` is the first checkout, still at the
  # old recipe, which caps ``nim`` below 2.3. The back-edge names the project
  # being solved, so it must resolve to the tree being locked. Resolved to the
  # namesake beside ``producer`` instead, the solve read the OLD recipe's
  # ``nim >=2.2 <2.3`` next to the root's ``nim >=2.4 <3.0`` and was UNSAT,
  # and a lock written for one revision would have recorded another's
  # constraints. Real git repositories and worktrees, the built engine and
  # the real provider compile and solve; nothing is mocked.
  #
  # The producer's DIRECTORY (``producer-repo``) differs from its PACKAGE
  # (``producer``), as ``reprobuild-test-adapters`` / ``repro_test_adapters``
  # do: the consumer's ``uses:`` names the directory, so the DSL's
  # compile-time cycle check (keyed by package) does not refuse the pair, and
  # the cycle is left to the lock fold, which walks the recipes on disk.
  test "t_lock_refresh_resolves_a_uses_back_edge_to_the_root_being_solved":
    let gitBin = findExe("git")
    require gitBin.len > 0
    require fileExists(reproBinary)
    for layout in ["worktree", "clone"]:
      checkpoint("second checkout of the root: " & layout)
      let scratch = getTempDir() / ("uses-back-edge-" & layout & "-" &
        $getCurrentProcessId())
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)
      let producer = scratch / "producer-repo"
      let stale = scratch / "consumer"
      createDir(producer)
      initRepo(gitBin, producer)
      require git(gitBin, producer,
        "remote set-url origin https://example.invalid/acme/producer-repo.git").code == 0
      writeFile(producer / "repro.nim", """
import repro_project_dsl

package producer:
  defaultToolProvisioning "path"
  library producer
  uses:
    "consumer"
""")
      require git(gitBin, producer, "add repro.nim").code == 0
      require git(gitBin, producer, "commit -q -m producer").code == 0

      createDir(stale)
      initRepo(gitBin, stale)
      require git(gitBin, stale,
        "remote set-url origin https://example.invalid/acme/consumer.git").code == 0
      const recipe = """
import repro_project_dsl

package consumer:
  defaultToolProvisioning "path"
  library consumer
  uses:
    "$nim"
    "producer-repo"
"""
      writeFile(stale / "repro.nim", recipe.replace("$nim", "nim >=2.2 <2.3"))
      require git(gitBin, stale, "add repro.nim").code == 0
      require git(gitBin, stale, "commit -q -m old-recipe").code == 0
      let oldRev = git(gitBin, stale, "rev-parse HEAD").output.strip()

      # The second checkout sits one level deeper than ``producer``, so
      # sibling discovery reaches ``producer`` by walking up, and from
      # ``producer`` the name ``consumer`` lands on the stale first checkout:
      # the route the issue measured (``reprobuild-wt-*`` beside a shared
      # ``reprobuild``).
      let root = scratch / "elsewhere" / "consumer-second"
      createDir(scratch / "elsewhere")
      if layout == "worktree":
        require git(gitBin, stale, "worktree add -q -b newer " & q(root)).code == 0
      else:
        require run(q(gitBin) & " clone -q " & q(stale) & " " & q(root)).code == 0
        require git(gitBin, root, "config user.email t@example.invalid").code == 0
        require git(gitBin, root, "config user.name Tester").code == 0
        require git(gitBin, root,
          "remote set-url origin https://example.invalid/acme/consumer.git").code == 0
      writeFile(root / "repro.nim", recipe.replace("$nim", "nim >=2.4 <3.0"))
      require git(gitBin, root, "add repro.nim").code == 0
      require git(gitBin, root, "commit -q -m newer-recipe").code == 0
      let newRev = git(gitBin, root, "rev-parse HEAD").output.strip()
      require newRev != oldRev

      let refresh = run(q(reproBinary) & " lock refresh " & q(root))
      checkpoint(refresh.output)
      check refresh.code == 0
      check "UNSAT" notin refresh.output
      let lockPath = root / "repro.lock"
      require fileExists(lockPath)
      let body = readFile(lockPath)
      let lock = parseSolvedGraphLock(body)
      var nimVersion = ""
      for pkg in lock.packages:
        if pkg.name == "nim": nimVersion = pkg.version
      # The root's own range governs: the floor of ``>=2.4``.
      check nimVersion == "2.4.0"
      # One record of the root, at the revision being locked; the stale
      # checkout is neither a sibling nor a second ``consumer``.
      check body.count("self = \"true\"") == 1
      check body.count("{ name = \"consumer\", self = \"true\"") == 1
      check "{ name = \"consumer\", coord_kind" notin body
      check newRev in body
      check oldRev notin body
      check "{ name = \"producer-repo\", coord_kind = \"vcs\"" in body
      let validated = run(q(reproBinary) & " lock validate " & q(root))
      checkpoint(validated.output)
      check validated.code == 0
      # The stale checkout was read for nothing it should not be: it is
      # untouched.
      check not fileExists(stale / "repro.lock")
