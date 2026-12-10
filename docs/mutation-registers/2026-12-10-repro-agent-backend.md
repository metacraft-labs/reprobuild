# Mutation register — `libs/repro_agent_backend` (the ReproOS agent host's Reprobuild backend)

**What is under test.** The library the agent host delegates to: ownership
(`ownership.nim`: an installed file to the package, prefix, recipe and
generations that account for it), the workspace (`checkout.nim`: an exact,
tagged copy of the recipe and its diff), the preview decision
(`preview_strategy.nim`: HCR only on proof, restart otherwise, with the
reason), staging (`stage.nim`: the change as a recipe-relative v1 Remix
patch, a signed draft overlay, an export bundle, declared health checks) and
the backend operations (`backend.nim`: ownership, checkout, diff, build, test,
preview, generation activation and rollback, remix capture/export, reapply,
compose).

**The oracle is the module's own suite**, `libs/repro_agent_backend/tests/`.
The end-to-end gates that drive the same code through a real `repro`
(`tests/e2e/agent-harbor/t_e2e_agent_harbor_*`) are NOT part of it: they need
`build/bin/repro` and were not run for this register. A leg that only they
could kill is listed as such, not as killed.

**How the pass was run.** A hand-rolled pass (the repository has no mutation
tool for Nim). For each leg, one at a time: record the target's sha256, apply
ONE exact string replacement (the `replace` text must occur exactly once in
the file), compile the module's test files into one aggregate binary, run it
under `timeout 300`, record the result, and restore the target **by file
copy**, checking the hash matches the one recorded first. The aggregate
`include`s, in this order:

```
include ../../libs/repro_agent_backend/tests/t_agent_ownership_and_checkout
include ../../libs/repro_agent_backend/tests/t_agent_preview_strategy
include ../../libs/repro_agent_backend/tests/t_agent_record_and_workspace
include ../../libs/repro_agent_backend/tests/t_agent_preview_changes
include ../../libs/repro_agent_backend/tests/t_agent_stage_overlay
include ../../libs/repro_agent_backend/tests/t_agent_backend_operations
```

(saved as `build/mut/all.nim`, compiled with
`nim c --hints:off -o:/tmp/mut/all build/mut/all.nim` inside the dev shell).
The first two files are the suite as it was before this register, unchanged,
and every one of their cases runs to completion before any new case starts
(`unittest` runs a case where it is defined). So one run scores both columns:

* **before** — killed when any of the ten cases of the two original files did
  not report `[OK]` (a failure, a crash, or a hang cut off by the timeout);
* **after** — killed when the binary as a whole did not exit 0.

A leg that does not compile would be *stillborn* and counted in neither
column; none was.

**How to re-measure one leg.** From the repository root, inside the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, exactly one occurrence;
# ⏎ in the table stands for a newline)
nim c --hints:off -o:/tmp/leg-bin build/mut/all.nim
timeout 300 /tmp/leg-bin                                # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Every target below is under `libs/repro_agent_backend/src/repro_agent_backend/`.

## Result

Measured **2026-12-10** against `agents` at `2075be9` (the module's sources
are unchanged up to `721b015`, the base of this change), with the test files
of this change. Every leg restored to the hash recorded first.

| | legs | killed | survived | stillborn | kill rate |
|---|---|---|---|---|---|
| **before** (the two original files) | 125 | 21 | 104 | 0 | 16.8% |
| **after** (all six files) | 125 | 115 | 10 | 0 | 92.0% |

Of the ten legs that survive the full suite, six are **equivalent** (no
observable difference), one needs a machine-wide git configuration a test may
not write, one is reachable only through a real `repro build`, and two are
killable only by timing tests. Excluding the six equivalent legs, the suite
kills 115 of 119 (96.6%).

| file | legs | killed before | killed after |
|---|---|---|---|
| `preview_strategy.nim` | 15 | 9 | 15 |
| `ownership.nim` | 19 | 7 | 18 |
| `checkout.nim` | 22 | 5 | 20 |
| `stage.nim` | 26 | 0 | 23 |
| `backend.nim` | 43 | 0 | 39 |

The new test files and the legs they were written for:

| test file | legs it kills that the original suite missed |
|---|---|
| `t_agent_record_and_workspace.nim` | OW4–OW8, OW10, OW13, OW14, OW17–OW19, CO1, CO3–CO6, CO8–CO11, CO14–CO18, CO21 |
| `t_agent_preview_changes.nim` | PS1, PS2, PS11–PS14 |
| `t_agent_stage_overlay.nim` | ST1–ST7, ST9–ST22, ST25, ST26 |
| `t_agent_backend_operations.nim` | BE1–BE9, BE11–BE40 (and OW14, CO6, ST16–ST19 with the files above) |

## Findings the pass surfaced (not fixed here; tests-only change)

* **`homeGenerations` is not filtered to profile roots.** `OwnershipRecord.homeGenerations`
  is documented as "Store roots of kind profile that hold the prefix", but
  `resolveOwnership` (`ownership.nim`, the `for r in store.rootsHolding(...)`
  loop) adds every root that holds the prefix — session, pin and workspace
  roots included — because `rootsHolding` does not look at the root's kind.
  A test asserting the documented behaviour would be red, so none is
  committed; the committed case registers only a profile root.
* **`generation.stage` without an `intent` argument cannot succeed.**
  `draftManifest` copies `op.arg("intent")` into the manifest, and
  `validateManifest` refuses an empty intent (`invalid-text: intent is
  empty`), so a stage operation that omits `intent` fails after the build
  instead of being refused up front. Whether the host guarantees the
  argument is a question for the protocol owner.

## Legs

### `preview_strategy.nim`

| leg | replace | with | before | after | killed by / disposition |
|---|---|---|---|---|---|
| PS1 | `if p == "repro.nim" or p.endsWith` | `if false or p.endsWith` | survived | killed | a recipe is repro.nim at any depth, including the top, and only that |
| PS2 | `p.endsWith("/repro.nim")` | `p.endsWith("repro.nim")` | survived | killed | a recipe is repro.nim at any depth, including the top, and only that |
| PS3 | `      return true⏎  false` | `      return false⏎  false` | killed | killed | every missing proof falls back to restart with its reason; the changed paths are read from a git diff; a recipe is repro.nim at any depth, including the top, and only that |
| PS4 | `if hostProfile.len == 0:` | `if false:` | killed | killed | every missing proof falls back to restart with its reason |
| PS5 | `if not app.connected:` | `if false:` | killed | killed | every missing proof falls back to restart with its reason |
| PS6 | `if app.supportProfile != hostProfile:` | `if false:` | killed | killed | every missing proof falls back to restart with its reason |
| PS7 | `if SourceReloadCapability notin app.capabilities:` | `if false:` | killed | killed | every missing proof falls back to restart with its reason |
| PS8 | `if changedPaths.len == 0:` | `if changedPaths.len < 0:` | killed | killed | every missing proof falls back to restart with its reason |
| PS9 | `  if touchesDefinition(changedPaths):` | `  if false:` | killed | killed | every missing proof falls back to restart with its reason; a recipe is repro.nim at any depth, including the top, and only that |
| PS10 | `  PreviewDecision(strategy: psHcr,` | `  PreviewDecision(strategy: psRestart,` | killed | killed | HCR when the app's agent matches the host and the change is source; an application that proves HCR support is reported, not restarted |
| PS11 | `reason: "the application's HCR agent supports " & hostProfile)` | `reason: "")` | survived | killed | the HCR decision names the profile it relies on |
| PS12 | `      if sep > 0:` | `      if sep >= 0:` | survived | killed | only header lines name changed paths |
| PS13 | `if line.startsWith("diff --git a/"):` | `if "diff --git a/" in line:` | survived | killed | only header lines name changed paths |
| PS14 | `  defaultDirectSupportProfile()` | `  ""` | survived | killed | this host's direct profile is the one its agent advertises |
| PS15 | `        result.add rest[0 ..< sep]` | `        result.add rest[0 .. sep]` | killed | killed | the changed paths are read from a git diff; only header lines name changed paths |

### `ownership.nim`

| leg | replace | with | before | after | killed by / disposition |
|---|---|---|---|---|---|
| OW1 | `  first in ExcludedRecipeDirs` | `  false` | killed | killed | an installed executable resolves to its package, prefix and recipe; the workspace is an exact copy of the recipe, tagged as the base; definition files are listed sorted, without .repro/ and build/; a change that has not been built has nothing to preview |
| OW2 | `ExcludedRecipeDirs* = [".repro", "build"]` | `ExcludedRecipeDirs* = ["build"]` | killed | killed | an installed executable resolves to its package, prefix and recipe; definition files are listed sorted, without .repro/ and build/; a change that has not been built has nothing to preview |
| OW3 | `yieldFilter = {pcFile, pcLinkToFile, pcLinkToDir}` | `yieldFilter = {pcFile, pcLinkToDir}` | killed | killed | the workspace is an exact copy of the recipe, tagged as the base |
| OW4 | `  result.sort()⏎⏎proc recipeTreeDigest` | `⏎proc recipeTreeDigest` | survived | killed | definition files are listed sorted, without .repro/ and build/ |
| OW5 | `    if symlinkExists(p):⏎      manifest.add` | `    if false:⏎      manifest.add` | survived | killed | a symlink contributes its target text, never what lies outside |
| OW6 | `let exec = fpUserExec in getFilePermissions(p)` | `let exec = false` | survived | killed | the executable bit is part of a file's identity |
| OW7 | `var manifest = "reproos.agent.recipe-tree.v1\n"` | `var manifest = "reproos.agent.recipe-tree.v2\n"` | survived | killed | it is the documented manifest of path, kind and contents |
| OW8 | `manifest.add rel & "\t" & (if exec` | `manifest.add "\t" & (if exec` | survived | killed | it is the documented manifest of path, kind and contents |
| OW9 | `    if not dirExists(root):⏎      continue⏎` | *(nothing)* | survived | survived | **equivalent** — `walkDir` of a directory that does not exist yields nothing, so the skip changes no result |
| OW10 | `if kind notin {pcDir, pcLinkToDir}:` | `if kind notin {pcDir}:` | survived | killed | a recipe reached through a symlink in the catalog resolves |
| OW11 | `  if hits.len == 0:` | `  if hits.len < 0:` | killed | killed | refusals: not installed, rebuilt since, ambiguous |
| OW12 | `  if hits.len > 1:` | `  if hits.len > 2:` | killed | killed | refusals: not installed, rebuilt since, ambiguous |
| OW13 | `  if receipt.adapter != "install-mirror":` | `  if false:` | survived | killed | a prefix another adapter realized has no recipe to modify |
| OW14 | `    result.homeGenerations.add r` | `    discard r` | survived | killed | the home generations that hold the prefix are named; a package resolves through the catalog, and the record is whole |
| OW15 | `pending: @PendingFacts)` | `pending: @[])` | killed | killed | an installed executable resolves to its package, prefix and recipe; the workspace records what it was checked out from; a package resolves through the catalog, and the record is whole |
| OW16 | `recipeTreeDigest: recipeTreeDigest(root / name)` | `recipeTreeDigest: ""` | killed | killed | an installed executable resolves to its package, prefix and recipe; the workspace is an exact copy of the recipe, tagged as the base; an edit is a diff against the base; build state is not; the base commit has the fixed identity and date; the user's git configuration and GIT_* environment do not apply; the executable bit survives the checkout; the workspace records what it was checked out from; created files are in the diff; build state and renames are not; a catalog beside the store, sharing its name prefix, is not inside it; a checkout is recorded, so its workspace can be diffed |
| OW17 | `receiptDigest: hexOf(row.receiptDigest)` | `receiptDigest: ""` | survived | killed | the record binds the receipt and the lock identity |
| OW18 | `lockIdentity: receipt.lockIdentity` | `lockIdentity: ""` | survived | killed | the record binds the receipt and the lock identity |
| OW19 | `    result.add h[int(x and 0xf)]` | `    result.add h[int(x shr 4)]` | survived | killed | it is the documented manifest of path, kind and contents; the record binds the receipt and the lock identity |

### `checkout.nim`

| leg | replace | with | before | after | killed by / disposition |
|---|---|---|---|---|---|
| CO1 | `  result["GIT_CONFIG_GLOBAL"] = "/dev/null"⏎` | *(nothing)* | survived | killed | the user's git configuration and GIT_* environment do not apply |
| CO2 | `  result["GIT_CONFIG_NOSYSTEM"] = "1"⏎` | *(nothing)* | survived | survived | **survived, not killable hermetically** — needs a machine-wide git configuration (`$(prefix)/etc/gitconfig` of the git on PATH); a test may not write one. Not equivalent |
| CO3 | `    if not k.startsWith("GIT_"):` | `    if true:` | survived | killed | the user's git configuration and GIT_* environment do not apply |
| CO4 | `  result["GIT_AUTHOR_DATE"] = FixedDate⏎  result["GIT_COMMITTER_DATE"] = FixedDate` | *(nothing)* | survived | killed | the base commit has the fixed identity and date |
| CO5 | `  result["GIT_AUTHOR_NAME"] = "ReproOS"⏎` | `  result["GIT_AUTHOR_NAME"] = "Someone"⏎` | survived | killed | the base commit has the fixed identity and date |
| CO6 | `  if res.code != 0:⏎    raise newException(CheckoutError, "git "` | `  if false:⏎    raise newException(CheckoutError, "git "` | survived | killed | a directory that is not a workspace is an error, not an empty diff; a conflicting reapply keeps the clean hunks and names the rejected |
| CO7 | `    if symlinkExists(s):⏎      createSymlink` | `    if false:⏎      createSymlink` | killed | killed | the workspace is an exact copy of the recipe, tagged as the base; an edit is a diff against the base; build state is not |
| CO8 | `      copyFileWithPermissions(s, d)` | `      copyFile(s, d)` | survived | killed | the base commit has the fixed identity and date; the user's git configuration and GIT_* environment do not apply; the executable bit survives the checkout; the workspace records what it was checked out from; created files are in the diff; build state and renames are not |
| CO9 | `if recipe == store or recipe.startsWith` | `if recipe.startsWith` | survived | killed | a recipe at the store root is refused as inside the store |
| CO10 | `recipe.startsWith(store & DirSep)` | `recipe.startsWith(store)` | survived | killed | a catalog beside the store, sharing its name prefix, is not inside it |
| CO11 | `  if storeRoot.len > 0:⏎` | `  if false:⏎` | survived | killed | a recipe at the store root is refused as inside the store |
| CO12 | `    raise newException(CheckoutError, "checkout root is not empty: " & root)` | `    discard` | killed | killed | a checkout refuses a non-empty root and a recipe inside the store |
| CO13 | `    removeDir(root)⏎    createDir(root)⏎` | *(nothing)* | killed | killed | a recipe that changes after resolution is refused |
| CO14 | `"/*/.repro/\n/*/build/\n/.reproos-agent/\n"` | `"/*/build/\n/.reproos-agent/\n"` | survived | killed | created files are in the diff; build state and renames are not |
| CO15 | `  writeFile(root / OwnershipFile, renderOwnership(rec))⏎` | *(nothing)* | survived | killed | the workspace records what it was checked out from |
| CO16 | `    result.add "pending=" & p & "\n"⏎⏎proc createCheckout` | `    discard p⏎⏎proc createCheckout` | survived | killed | the workspace records what it was checked out from |
| CO17 | `  discard git(root, ["add", "--all", "--intent-to-add"])⏎` | *(nothing)* | survived | killed | created files are in the diff; build state and renames are not |
| CO18 | `"--no-ext-diff", "--no-renames",` | `"--no-ext-diff",` | survived | killed | created files are in the diff; build state and renames are not |
| CO19 | `  git(root, ["diff", "--no-color",` | `  git(root, ["diff",` | survived | survived | **equivalent** — git's stdout is a pipe and every configuration that could force colour (`color.ui=always`) is neutralised by `GIT_CONFIG_GLOBAL=/dev/null`/`GIT_CONFIG_NOSYSTEM`, so no colour is ever emitted |
| CO20 | `  discard git(root, ["tag", BaseTag])⏎` | *(nothing)* | killed | killed | the workspace is an exact copy of the recipe, tagged as the base; an edit is a diff against the base; build state is not; the base commit has the fixed identity and date; the user's git configuration and GIT_* environment do not apply; the executable bit survives the checkout; the workspace records what it was checked out from; created files are in the diff; build state and renames are not; a catalog beside the store, sharing its name prefix, is not inside it; a checkout is recorded, so its workspace can be diffed |
| CO21 | `("recipe-tree", r.recipeTreeDigest)]:` | `("recipe-tree", "")]:` | survived | killed | the workspace records what it was checked out from |
| CO22 | `baseCommit: git(root, ["rev-parse", BaseTag]).strip)` | `baseCommit: git(root, ["rev-parse", BaseTag]))` | killed | killed | the workspace is an exact copy of the recipe, tagged as the base; a catalog beside the store, sharing its name prefix, is not inside it |

### `stage.nim`

| leg | replace | with | before | after | killed by / disposition |
|---|---|---|---|---|---|
| ST1 | `      if parts.len != 2 or not parts[0].startsWith("a/" & pre) or⏎          not parts[1].startsWith("b/" & pre):` | `      if parts.len != 2:` | survived | killed | a change to a path outside the recipe is refused |
| ST2 | `l = "diff --git a/" & parts[0][2 + pre.len .. ^1]` | `l = "diff --git a/" & parts[0][2 .. ^1]` | survived | killed | a workspace diff is rewritten relative to the recipe directory |
| ST3 | `    elif l.startsWith("--- ") or l.startsWith("+++ "):⏎      raise newException(StageError, "the change edits a path outside " &⏎        "the recipe: " & l.strip)⏎` | *(nothing)* | survived | killed | a ---/+++ pair outside the recipe is refused without a git header |
| ST4 | `  if result.len == 0:⏎    raise newException(StageError, "there is no change to stage")` | `  if false:⏎    raise newException(StageError, "there is no change to stage")` | survived | killed | an empty change is refused as nothing to stage |
| ST5 | `    discard parseUnifiedDiff(result, 1)` | `    discard` | survived | killed | a change v1 patches cannot carry is refused with the reader's reason |
| ST6 | `      l = "+++ b/" & l[("+++ b/" & pre).len .. ^1]` | `      discard` | survived | killed | a workspace diff is rewritten relative to the recipe directory |
| ST7 | `  if path.len == 0 or not fileExists(path):` | `  if path.len == 0:` | survived | killed | output that is not a graph naming an artifact is refused |
| ST8 | `    except JsonParsingError, ValueError:⏎      raise newException(StageError, "repro graph did not print JSON")` | `    except JsonParsingError:⏎      raise newException(StageError, "repro graph did not print JSON")` | survived | survived | **equivalent** — `parseJson` reports every syntax error as `JsonParsingError`, the narrower clause |
| ST9 | `  for c in s.toLowerAscii:` | `  for c in s:` | survived | killed | the target is the original recipe, and the patch is the change |
| ST10 | `  if result.len == 0 or result[0] notin {'a'..'z', '0'..'9'}:` | `  if result.len == 0:` | survived | killed | a remix name starts with a letter or digit |
| ST11 | `  checks.sort(proc (a, b: HealthCheck): int =⏎    result = cmp(ord(a.kind), ord(b.kind))⏎    if result == 0: result = cmp(a.target, b.target))⏎` | *(nothing)* | survived | killed | checks and parents are in canonical order, whatever the caller's; the overlay stores the signed manifest and the patch blob |
| ST12 | `    parents: sortedParents(parents),` | `    parents: parents,` | survived | killed | checks and parents are in canonical order, whatever the caller's |
| ST13 | `      catalogRevision: rec.recipeTreeDigest,` | `      catalogRevision: "",` | survived | killed | the target is the original recipe, and the patch is the change; checks and parents are in canonical order, whatever the caller's; the overlay stores the signed manifest and the patch blob; the export bundle carries the manifest and every blob it references |
| ST14 | `    intent: intent,` | `    intent: "",` | survived | killed | the target is the original recipe, and the patch is the change; checks and parents are in canonical order, whatever the caller's; the overlay stores the signed manifest and the patch blob; the export bundle carries the manifest and every blob it references |
| ST15 | `    version: "0.0.0-local." & hexOf(blob.id)[0 ..< 12],` | `    version: "0.0.0-local",` | survived | killed | the version follows the patch |
| ST16 | `  writeFile(dir / "blobs" / hexOf(blobId(bytesOf(patch))), patch)⏎` | *(nothing)* | survived | killed | the overlay stores the signed manifest and the patch blob; the export bundle carries the manifest and every blob it references; capture names the overlay, export writes its bundle, submit is not wired; two staged changes compose into one workspace carrying both; a composition needs two releases and refuses a blocked one |
| ST17 | `    entries.add (bekBlob, bytesOf(readFile(p)))` | `    discard p` | survived | killed | the export bundle carries the manifest and every blob it references; capture names the overlay, export writes its bundle, submit is not wired |
| ST18 | `    if item.len == 0:⏎      continue⏎` | *(nothing)* | survived | killed | no checks, and empty entries, declare nothing; without a driver there is no generation to act on |
| ST19 | `        of hcUnitActive: "unit-active"` | `        of hcUnitActive: "unit-not-failed"` | survived | killed | every kind is spelled as the manifest spells it; a failing check rolls back to the generation that was active |
| ST20 | `      else: 30'u32` | `      else: 0'u32` | survived | killed | the timeout is optional and defaults to 30 seconds; checks and parents are in canonical order, whatever the caller's; the overlay stores the signed manifest and the patch blob |
| ST21 | `          raise newException(StageError, "health check timeout " & parts[2].escape)` | `          0'u32` | survived | killed | a malformed check is refused, never guessed |
| ST22 | `      raise newException(StageError, "unknown health check " & parts[0].escape)` | `      discard` | survived | killed | a malformed check is refused, never guessed |
| ST23 | `  validateManifest(m)⏎` | *(nothing)* | survived | survived | **equivalent** — `newManifestEnvelope` encodes through `encodeManifest`, which calls `validateManifest` itself (`repro_remix/codec.nim`), so an invalid manifest is still refused before anything is written |
| ST24 | `  discard decodeAndVerify(bytes)⏎` | *(nothing)* | survived | survived | **equivalent** — reads back the envelope it just encoded and signed; with a correct codec it cannot fail |
| ST25 | `      if a[i] != b[i]: return cmp(a[i], b[i])` | `      if a[i] != b[i]: return cmp(b[i], a[i])` | survived | killed | checks and parents are in canonical order, whatever the caller's |
| ST26 | `    if parts.len < 2:` | `    if parts.len < 1:` | survived | killed | a malformed check is refused, never guessed |

### `backend.nim`

| leg | replace | with | before | after | killed by / disposition |
|---|---|---|---|---|---|
| BE1 | `  if target == ActiveAppTarget:` | `  if false:` | survived | killed | active-app resolves the captured executable, and nothing without one |
| BE2 | `    if b.activeAppPath.len == 0:⏎      raise newException(OwnershipError, "no active application was captured")⏎` | *(nothing)* | survived | killed | active-app resolves the captured executable, and nothing without one |
| BE3 | `    if info.storeRelativePath.len > 0:` | `    if true:` | survived | killed | a package with no installed output is refused as no-recipe |
| BE4 | `    result.add "home-generation=" & g & "\n"` | `    discard g` | survived | killed | a package resolves through the catalog, and the record is whole |
| BE5 | `  for p in r.pending:⏎    result.add "pending=" & p & "\n"⏎⏎proc ownershipFor` | `⏎proc ownershipFor` | survived | killed | a package resolves through the catalog, and the record is whole |
| BE6 | `    let co = createCheckout(rec, root, storeRoot = b.storeRoot)⏎    b.checkouts[root] = co⏎    OpResult(status: osCompleted, output: "base="` | `    let co = createCheckout(rec, root, storeRoot = b.storeRoot)⏎    OpResult(status: osCompleted, output: "base="` | survived | killed | a checkout is recorded, so its workspace can be diffed; a build runs repro in the package directory against the preview store; a test builds the named edge, `test` by default; a failing build fails with the command, its exit code and its output; the baseline runs the installed executable with its own HOME; a failing preview fails with its exit code; an executable outside the prefix is refused; a change that has not been built has nothing to preview; an application that proves HCR support is reported, not restarted |
| BE7 | `  if op.kind == okPreviewStop:⏎    return OpResult(status: osCompleted)⏎` | *(nothing)* | survived | killed | preview.stop has nothing to stop |
| BE8 | `    let baseline = op.arg("baseline") == "1"` | `    let baseline = false` | survived | killed | the baseline runs the installed executable with its own HOME; a failing preview fails with its exit code; an executable outside the prefix is refused |
| BE9 | `    if decision.strategy == psHcr:` | `    if false:` | survived | killed | an application that proves HCR support is reported, not restarted |
| BE10 | `    if not isCanonicalRelPath(exeRel):` | `    if false:` | survived | survived | **equivalent** — `resolveBeneath` refuses the same non-canonical path with `path-escape`, and the backend reports the refusal the same way |
| BE11 | `    let env = b.childEnv([("HOME", home),` | `    let env = b.childEnv([("HOME_UNUSED", home),` | survived | killed | the baseline runs the installed executable with its own HOME |
| BE12 | `    OpResult(status: (if code == 0: osCompleted else: osFailed),` | `    OpResult(status: osCompleted,` | survived | killed | a failing preview fails with its exit code |
| BE13 | `               prefix.relativePath(if baseline: b.storeRoot⏎                                   else: b.previewStoreRoot),` | `               prefix,` | survived | killed | the baseline runs the installed executable with its own HOME |
| BE14 | `      args = op.arg("args").split('\0')` | `      args = op.arg("args").split(' ')` | survived | killed | the baseline runs the installed executable with its own HOME |
| BE15 | `        output.add buf.toOpenArray(0, n - 1).join("")⏎        if b.checkpoint(0):` | `        if b.checkpoint(0):` | survived | killed | a build runs repro in the package directory against the preview store; a test builds the named edge, `test` by default; a failing build fails with the command, its exit code and its output; the baseline runs the installed executable with its own HOME |
| BE16 | `  for (k, v) in b.extraEnv:⏎    result[k] = v⏎` | *(nothing)* | survived | killed | the baseline runs the installed executable with its own HOME |
| BE17 | `  for (k, v) in overrides:⏎    result[k] = v⏎` | *(nothing)* | survived | killed | a build runs repro in the package directory against the preview store; the baseline runs the installed executable with its own HOME |
| BE18 | `  let env = b.childEnv([("REPRO_STORE_ROOT", b.previewStoreRoot),⏎                        ("REPRO_INSTALL_MIRROR_MODE", "hashed")])⏎  let (code, output) = b.run(b.reproExe, args, co.packageDir, env)` | `  let env = b.childEnv([("REPRO_INSTALL_MIRROR_MODE", "hashed")])⏎  let (code, output) = b.run(b.reproExe, args, co.packageDir, env)` | survived | killed | a build runs repro in the package directory against the preview store |
| BE19 | `  if code != 0:⏎    return OpResult(status: osFailed, detail: "repro " & args.join(" ") &⏎      " exited " & $code, output: output.tail)⏎  OpResult(status: osCompleted, detail: co.previewOutput` | `  OpResult(status: osCompleted, detail: co.previewOutput` | survived | killed | a failing build fails with the command, its exit code and its output |
| BE20 | `    let target = if op.arg("target").len > 0: op.arg("target") else: "test"` | `    let target = if op.arg("target").len > 0: op.arg("target") else: "build"` | survived | killed | a test builds the named edge, `test` by default |
| BE21 | `    if op.arg("target").len > 0:⏎      args.add op.arg("target")⏎    b.reproIn(co, args)` | `    b.reproIn(co, args)` | survived | killed | a build runs repro in the package directory against the preview store; a failing build fails with the command, its exit code and its output |
| BE22 | `  if b.driver.isNil: "" else: b.driver.current()` | `  ""` | survived | killed | activation switches, runs the checks, and keeps a healthy generation |
| BE23 | `    if argv[0].len == 0 or '/' in argv[0] or not fileExists(cmd):` | `    if argv[0].len == 0 or not fileExists(cmd):` | survived | killed | a failing check rolls back to the generation that was active |
| BE24 | `    defer: b.timeoutSeconds = saved⏎` | *(nothing)* | survived | killed | activation switches, runs the checks, and keeps a healthy generation |
| BE25 | `    if not isCanonicalRelPath(h.target):⏎      return (false, "path-exists target is not a relative path")⏎` | *(nothing)* | survived | killed | a failing check rolls back to the generation that was active |
| BE26 | `    if not fileExists(bin.parentDir / h.target) and⏎        not dirExists(bin.parentDir / h.target):` | `    if not fileExists(bin.parentDir / h.target):` | survived | killed | activation switches, runs the checks, and keeps a healthy generation |
| BE27 | `    (false, $h.kind & " needs a system generation")` | `    (true, "")` | survived | killed | a failing check rolls back to the generation that was active |
| BE28 | `      b.driver.rollbackTo(previous)⏎` | *(nothing)* | survived | killed | a failing check rolls back to the generation that was active |
| BE29 | `    if not ok:⏎      b.driver.rollbackTo(previous)` | `    if ok:⏎      b.driver.rollbackTo(previous)` | survived | killed | activation switches, runs the checks, and keeps a healthy generation; a failing check rolls back to the generation that was active |
| BE30 | `  if b.driver.isNil:⏎    return failed("this host has no generation driver")⏎` | *(nothing)* | survived | killed | without a driver there is no generation to act on |
| BE31 | `      b.driver.rollbackTo(op.target)⏎      OpResult(status: osCompleted, detail: "generation=" & b.driver.current())` | `      OpResult(status: osCompleted, detail: "generation=" & b.driver.current())` | survived | killed | a rollback makes the named generation current |
| BE32 | `  if not b.staged.hasKey(op.target):⏎    return failed("no staged change " & op.target)⏎  let change` | `  let change` | survived | killed | activating a release that was never staged switches nothing |
| BE33 | `      writeFile(dir / "export.bundle", s)` | `      discard s` | survived | killed | capture names the overlay, export writes its bundle, submit is not wired |
| BE34 | `      failed("registry submission is not wired to this backend")` | `      OpResult(status: osCompleted)` | survived | killed | capture names the overlay, export writes its bundle, submit is not wired |
| BE35 | `      discard git(root, ["apply", "-p1", "--directory=" & rec.recipeName,⏎                         "--reject", "--whitespace=nowarn", patchFile])` | `      discard git(root, ["apply", "-p1", "--directory=" & rec.recipeName,⏎                         "--whitespace=nowarn", patchFile])` | survived | killed | a conflicting reapply keeps the clean hunks and names the rejected |
| BE36 | `          rejects.add rec.recipeName & "/" & p` | `          rejects.add p` | survived | killed | a conflicting reapply keeps the clean hunks and names the rejected |
| BE37 | `    if members.len < 2:` | `    if members.len < 1:` | survived | killed | a composition needs two releases and refuses a blocked one |
| BE38 | `      isBlocked: proc (id: Digest32): bool = toHex(id) in blockedSet,` | `      isBlocked: proc (id: Digest32): bool = false,` | survived | killed | a composition needs two releases and refuses a blocked one |
| BE39 | `    b.compositionParents[root] = hexes⏎` | *(nothing)* | survived | killed | two staged changes compose into one workspace carrying both |
| BE40 | `  let previous = b.driver.current()⏎` | `  let previous = ""⏎` | survived | killed | activation switches, runs the checks, and keeps a healthy generation; a failing check rolls back to the generation that was active |
| BE41 | `  if rel.len == 0 or rel == co.ownership.prefixPath.relativePath(b.storeRoot):` | `  if rel.len == 0:` | survived | survived | **out of the module suite's reach** — the guard runs in `generation.stage` after a real `repro build`; only the end-to-end gate `t_e2e_agent_harbor_change_to_generation_and_remix` (needs `build/bin/repro`, not run here) can reach it |
| BE42 | `        output.add buf.toOpenArray(0, n - 1).join("")⏎      break` | `        discard n⏎      break` | survived | survived | **timing-dependent** — which of the two read loops drains the last bytes depends on when the child exits relative to `select`; killing it needs a timing test (out of scope) |
| BE43 | `    if epochTime() > deadline:` | `    if false:` | survived | survived | **timing-only** — killing it needs a test that waits for a deadline (out of scope) |
