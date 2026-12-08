## Cross-Repo-Source-Consumption SC-AREQ1, SC-AREQ2, SC-AREQ4 and SC-AREQ5
## (§5.2.1): a lock-pinned producer lives once per host, in the store, and
## the repositories that use it find it through `.repro/deps/<name>` and
## `REPRO_DEP_<NAME>`.
##
## Fixture (black-box, the built `./build/bin/repro`, real git, every path in
## a fresh scratch directory; `REPRO_STORE_ROOT` names a store this test owns,
## so nothing reaches the user's store):
##
##   <scratch>/
##     store/                      REPRO_STORE_ROOT
##     remotes/
##       libdep/                   a git repo: `package libdep`, marker.txt
##       exeprod/                  a git repo: `uses: "libdep"`, its OWN lock
##                                 pinning libdep; its build edge writes
##                                 build/bin/exeprod, which prints the
##                                 marker it read through
##                                 `.repro/deps/libdep/marker.txt`
##     wsA/consumer/, wsB/consumer/
##                                 two workspaces, one consumer each, whose
##                                 locks pin exeprod at the same revision; no
##                                 sibling checkout of either producer
##
## Cases:
##   1. Both consumers build. Each resolves exeprod to the ONE realisation
##      `<store>/sources/exeprod/<rev>/`; neither has
##      `.repro/cross-repo-producers/`. The realisation is read-only, holds
##      no build product, and its `.repro/deps/libdep` is the relative link
##      `../../../../libdep/<libdep rev>` (a producer's own dependencies
##      resolve from its OWN lock, transitively, in the store). The consumer's
##      `.repro/deps/exeprod` names the realisation, and the edge's
##      `REPRO_DEP_EXEPROD` names it too.
##   2. Store verification ignores `.repro/` (the second build reuses the
##      realisation that carries `.repro/deps/`), and refuses a changed
##      tracked file and a non-link entry under `.repro/deps/`, naming the
##      path (SC-AREQ4).
##   3. After a lock change, `repro health` names the stale link with the
##      target it has and the target the lock expects; the next `repro exec`
##      retargets it before running the command, which reads the new target
##      (SC-AREQ5).
##
## Falsifying mutation: against reprobuild 5f45f0b7c (before the store
## placement), case 1 fails at the first store-path check — the producer is
## fetched into `<consumer>/.repro/cross-repo-producers/exeprod/<rev>` — and
## the `.repro/deps` and `REPRO_DEP_EXEPROD` checks fail because nothing
## writes them. The verification and health cases fail for the same reason.
##
## No mocks: real git repositories serve as remotes (a `file` path URL), and
## the real engine fetches, builds and links.

import repro_test_support/binary_cache_route
import std/[json, os, osproc, strutils, unittest]
import repro_test_support/reasoned_skip

import repro_lock

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

const libdepMarkerV1 = "LIBDEP-MARKER-V1-5c1e"

const libdepRepro = """
import repro_project_dsl

package libdep:
  build:
    discard aggregate("libdep-noop", actions = @[])
"""

const exeprodRepro = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package exeprod:
  defaultToolProvisioning "path"

  uses:
    "sh"
    "mkdir"
    "chmod"
    "cat"
    "libdep"

  executable exeprod:
    name: "exeprod"

  build:
    let buildExe = shell(
      command = "mkdir -p build/bin && " &
        "printf '#!/bin/sh\\necho %s\\n' \"$(cat .repro/deps/libdep/marker.txt)\" > build/bin/exeprod && " &
        "chmod +x build/bin/exeprod",
      actionId = "exeprod.build.exeprod",
      extraInputs = @[".repro/deps/libdep/marker.txt"],
      extraOutputs = @["build/bin/exeprod"],
      cacheable = false)
    appendRegisteredActionToolIdentityRefs(buildExe.id, ["mkdir", "chmod", "cat"])
"""

const consumerRepro = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package consumer:
  defaultToolProvisioning "path"

  uses:
    "sh"
    "mkdir"
    "exeprod"

  build:
    let consume = shell(
      command = "mkdir -p build && exeprod > build/exe.txt && " &
        "printf '%s' \"$REPRO_DEP_EXEPROD\" > build/dep.txt",
      actionId = "consumer.build.consume",
      extraOutputs = @["build/exe.txt", "build/dep.txt"],
      cacheable = false)
    appendRegisteredActionToolIdentityRefs(consume.id, ["exeprod", "mkdir"])
"""

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command & " 2>&1", workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc git(repo: string; args: varargs[string]): string =
  var cmd = "git -C " & q(repo)
  for a in args:
    cmd.add(" " & q(a))
  let r = run(cmd)
  doAssert r.code == 0, "git " & @args.join(" ") & " failed: " & r.output
  r.output.strip()

proc initRepo(repo: string) =
  discard git(repo, "init", "--quiet")
  discard git(repo, "config", "user.email", "store@example.invalid")
  discard git(repo, "config", "user.name", "Store Fixture")

proc commitAll(repo, message: string): string =
  discard git(repo, "add", "-A")
  discard git(repo, "commit", "--quiet", "-m", message)
  git(repo, "rev-parse", "HEAD")

proc writeLock(root: string; pins: openArray[tuple[name, url, rev: string]]) =
  var ld = LockedDependencies(
    schema: "reprobuild.solved-graph-lock.v2",
    platform: currentPlatformId(),
    optimal: true,
    inputsDigest: inputsDigestOf("store-fixture"))
  for pin in pins:
    ld.deps.add(LockedDep(name: pin.name, path: "",
      coordinates: Coordinates(kind: ckVcs, url: pin.url, revision: pin.rev),
      integrity: gitObjectMultihash("sha1", pin.rev),
      visibility: "public"))
  writeFile(root / "repro.lock", serializeLockedDependencies(ld))

proc isWritable(path: string): bool =
  let perms = getFilePermissions(path)
  fpUserWrite in perms or fpGroupWrite in perms or fpOthersWrite in perms

proc healthRow(doc: JsonNode; name: string): JsonNode =
  if doc.isNil or doc.kind != JObject:
    return newJNull()
  for check in doc{"checks"}.getElems():
    if check{"name"}.getStr() == name:
      return check
  newJNull()

proc parseHealth(output: string): JsonNode =
  let start = output.find('{')
  if start < 0:
    return newJNull()
  try: parseJson(output[start .. ^1])
  except CatchableError: newJNull()

proc makeWritable(path: string) =
  ## Restore owner write on ``path`` and every entry under it, so the scratch
  ## tree can be removed (the store makes its realisations read-only).
  if not (dirExists(path) or fileExists(path)):
    return
  discard run("chmod -R u+w " & q(path))

suite "lock-pinned producers live once per host, in the store":

  test "t_lock_pinned_producers_share_one_store_realisation":
    if not defined(posix) or findExe("git").len == 0 or
        findExe("sh").len == 0 or not fileExists(reproBinary):
      checkpoint("skipped — needs a POSIX host, git and sh on PATH and a " &
        "built ./build/bin/repro (`just build`); the Windows link shapes " &
        "are covered by t_windows_dependency_links_are_junctions_and_" &
        "relative_symlinks")
      skip("needs a POSIX host, git and sh on PATH and a built " &
        "./build/bin/repro (named above)")
    else:
      let scratch = getTempDir() / "store-producers-" & $getCurrentProcessId()
      makeWritable(scratch)
      removeDir(scratch)
      createDir(scratch)
      let store = scratch / "store"
      createDir(store)
      let savedStore = getEnv("REPRO_STORE_ROOT")
      putEnv("REPRO_STORE_ROOT", store)
      defer:
        if savedStore.len > 0: putEnv("REPRO_STORE_ROOT", savedStore)
        else: delEnv("REPRO_STORE_ROOT")
        makeWritable(scratch)
        removeDir(scratch)

      # ---- remotes ----
      let remotes = scratch / "remotes"
      let libdep = remotes / "libdep"
      createDir(libdep)
      initRepo(libdep)
      writeFile(libdep / "repro.nim", libdepRepro)
      writeFile(libdep / "marker.txt", libdepMarkerV1 & "\n")
      let libRev = commitAll(libdep, "libdep v1")

      let exeprod = remotes / "exeprod"
      createDir(exeprod)
      initRepo(exeprod)
      writeFile(exeprod / "repro.nim", exeprodRepro)
      writeFile(exeprod / ".gitignore", ".repro/\nbuild/\n")
      writeLock(exeprod, [(name: "libdep", url: libdep, rev: libRev)])
      let exeRev = commitAll(exeprod, "exeprod v1")

      # ---- two workspaces, one consumer each, the same pin ----
      var consumers: seq[string]
      for ws in ["wsA", "wsB"]:
        let consumer = scratch / ws / "consumer"
        createDir(consumer)
        writeFile(consumer / "repro.nim", consumerRepro)
        writeLock(consumer, [(name: "exeprod", url: exeprod, rev: exeRev)])
        consumers.add(consumer)

      let realisation = store / "sources" / "exeprod" / exeRev
      let libRealisation = store / "sources" / "libdep" / libRev
      let cacheRoot = scratch / "action-cache-root"
      createDir(cacheRoot)
      proc buildCmd(consumer: string): string =
        q(reproBinary) & " build " & q(consumer / "repro.nim") &
          " --tool-provisioning=path --daemon=off --log=quiet" &
          " --progress=quiet --measure=none --action-cache-root=" &
          q(cacheRoot)

      # ---- (1) both consumers build against ONE store realisation ----
      for consumer in consumers:
        let res = run(buildCmd(consumer), ReprobuildRepoRoot)
        checkpoint("build " & consumer & " exit=" & $res.code & "\n" &
          res.output)
        check res.code == 0
        check not dirExists(consumer / ".repro" / "cross-repo-producers")
        let exeTxt = consumer / "build" / "exe.txt"
        check fileExists(exeTxt)
        if fileExists(exeTxt):
          # The producer read its OWN dependency, at its OWN pin, through
          # its own `.repro/deps` in the store.
          check readFile(exeTxt).strip() == libdepMarkerV1
        let link = consumer / ".repro" / "deps" / "exeprod"
        check symlinkExists(link)
        if symlinkExists(link):
          check expandSymlink(link) == realisation
        let depTxt = consumer / "build" / "dep.txt"
        check fileExists(depTxt)
        if fileExists(depTxt):
          check readFile(depTxt) == realisation

      check dirExists(realisation)
      check fileExists(store / "sources" / "exeprod" / (exeRev & ".realised"))
      # Nothing else was materialised for exeprod: one revision, one tree.
      var trees = 0
      for kind, entry in walkDir(store / "sources" / "exeprod"):
        if kind in {pcDir, pcLinkToDir}:
          inc trees
      check trees == 1
      # Read-only, and no build product inside it.
      require dirExists(realisation)
      check not isWritable(realisation / "repro.nim")
      check not isWritable(realisation)
      check not dirExists(realisation / "build")
      check not fileExists(realisation / "build" / "bin" / "exeprod")
      # The producer's own dependency, transitively in the store, through a
      # RELATIVE link inside the realisation.
      check dirExists(libRealisation)
      let innerLink = realisation / ".repro" / "deps" / "libdep"
      check symlinkExists(innerLink)
      if symlinkExists(innerLink):
        check expandSymlink(innerLink) ==
          "../../../../libdep/" & libRev
        check fileExists(innerLink / "marker.txt")
      # The realisation minus `.repro/` is exactly the pinned revision.
      check run("GIT_OPTIONAL_LOCKS=0 git -C " & q(realisation) &
        " status --porcelain --untracked-files=all -- . " &
        q(":(exclude).repro")).output.strip() == ""

      # ---- (2) verification: `.repro/` ignored, tampering refused ----
      block verification:
        let consumer = consumers[0]
        # A changed tracked file.
        makeWritable(realisation)
        writeFile(realisation / "repro.nim", exeprodRepro & "\n# tampered\n")
        let tampered = run(buildCmd(consumer), ReprobuildRepoRoot)
        checkpoint("tampered build exit=" & $tampered.code & "\n" &
          tampered.output)
        check tampered.code != 0
        check "repro.nim" in tampered.output
        check realisation in tampered.output
        discard git(realisation, "checkout", "--", "repro.nim")
        # A non-link entry under `.repro/deps/`.
        writeFile(realisation / ".repro" / "deps" / "stray.txt", "x")
        let stray = run(buildCmd(consumer), ReprobuildRepoRoot)
        checkpoint("stray build exit=" & $stray.code & "\n" & stray.output)
        check stray.code != 0
        check "stray.txt" in stray.output
        removeFile(realisation / ".repro" / "deps" / "stray.txt")
        discard run("chmod -R a-w " & q(realisation))
        # Restored: the realisation verifies again and is reused.
        let again = run(buildCmd(consumer), ReprobuildRepoRoot)
        checkpoint("restored build exit=" & $again.code & "\n" & again.output)
        check again.code == 0

      # ---- (3) a lock change: health names the stale link, exec retargets
      # it before the command runs ----
      block staleLink:
        let consumer = consumers[1]
        writeFile(exeprod / "README", "v2\n")
        let exeRev2 = commitAll(exeprod, "exeprod v2")
        writeLock(consumer, [(name: "exeprod", url: exeprod, rev: exeRev2)])
        let realisation2 = store / "sources" / "exeprod" / exeRev2
        let health = run(q(reproBinary) & " health --workspace-root=" &
          q(consumer) & " --offline --json", consumer)
        checkpoint("health:\n" & health.output)
        let row = healthRow(parseHealth(health.output), "dependency-links")
        check row.kind == JObject
        if row.kind == JObject:
          check row{"status"}.getStr() != "ok"
          let detail = row{"detail"}.getStr() & row{"fullDetail"}.getStr()
          check ".repro/deps/exeprod" in detail
          check realisation in detail      # the target it has
          check realisation2 in detail     # the target the lock expects
          check row{"remedy"}.getStr().len > 0
        # Health never fetches: the new revision is still absent.
        check not dirExists(realisation2)
        let exec = run("REPRO_TOOL_PROVISIONING=path " & q(reproBinary) & " exec " & q(consumer) &
          " -- sh -c " &
          q("readlink .repro/deps/exeprod; printf 'ENV=%s\\n' \"$REPRO_DEP_EXEPROD\""),
          consumer)
        checkpoint("exec:\n" & exec.output)
        check exec.code == 0
        check (realisation2 & "\n") in exec.output
        check ("ENV=" & realisation2) in exec.output
        check symlinkExists(consumer / ".repro" / "deps" / "exeprod") and
          expandSymlink(consumer / ".repro" / "deps" / "exeprod") ==
            realisation2
        let healthAfter = run(q(reproBinary) & " health --workspace-root=" &
          q(consumer) & " --offline --json", consumer)
        let rowAfter = healthRow(parseHealth(healthAfter.output),
          "dependency-links")
        check rowAfter.kind == JObject
        if rowAfter.kind == JObject:
          check rowAfter{"status"}.getStr() == "ok"
