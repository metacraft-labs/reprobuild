## A stow file that was materialized by COPY follows its source: once the
## source under `stow/` changes, the next `repro home apply` copies it again.
##
## Where the host cannot make links (Windows without the symlink privilege
## or Developer Mode), a stow file is copied into `$HOME` and recorded as
## `stow-copy`, with the digest of the bytes it wrote. A link shows every
## edit of its source at once; a copy cannot, so the apply has to do it: the
## next apply after a source edit replaces the copy with the new content. The
## copy is still Reprobuild's own write -- its bytes are the ones the current
## generation recorded -- so this is not drift, and no `--reconcile-drift` is
## needed. A copy the user edited is different: it is drift, and stays
## refused.
##
## Through the real `build/bin/repro`, with the copy fallback forced by the
## materializer's own seams (`REPRO_TEST_STOW_DISABLE_SYMLINK=1`,
## `REPRO_TEST_STOW_DISABLE_JUNCTION=1`), so every host takes the branch
## Windows takes without the privilege:
##
## * `e2e_stow_copy_is_recopied_when_its_source_changes` -- `stow/p/.foo`
##   holds `a` and is applied (a copy at `~/.foo`). The source is edited to
##   `b`. `apply --plan` reports no drift and a replacement of the recorded
##   copy; `apply`, with no flag, exits 0 and leaves `b` at `~/.foo`, recorded
##   as a `stow-copy` again; a further apply is a verified no-op. `~/.bar`,
##   copied from a source that did not change, is a cache-hit throughout:
##   left in place, not deleted and copied again.
## * `e2e_edited_stow_copy_is_still_drift` -- the negative control: the user
##   edits `~/.foo` itself. Whether the source is unchanged or edited too, the
##   apply is refused as drift and the user's bytes are kept;
##   `--reconcile-drift` then replaces them with the source.
##
## No mocks: the real `build/bin/repro`, the real profile compile edge, the
## real planner and the real stow materializer, all in the harness's isolated
## sandbox. Platforms: every host.

import std/[os, strutils, times, unittest]
from repro_core/paths import extendedPath

import repro_home_generations
import repro_local_store

import ../m83/profile_compile_edge_harness

const
  Original = "a\n"
  Edited = "b\n"
  UsersOwn = "mine\n"
  Unchanged = "bar\n"

const PlainProfile = """
import repro_profile

profile "stowCopy":
  activity default:
    discard
"""

const CopyMode = [("REPRO_TEST_STOW_DISABLE_SYMLINK", "1"),
                  ("REPRO_TEST_STOW_DISABLE_JUNCTION", "1")]
  ## The materializer's seams: no symlink, no junction, so every stow file is
  ## copied.

proc show(label: string; r: ReproRun) =
  checkpoint(label & " -> exit " & $r.exitCode & "\n--- stdout\n" &
    r.stdout & "\n--- stderr\n" & r.stderr)

proc both(r: ReproRun): string = r.stdout & r.stderr

proc planItem(r: ReproRun; path: string): string =
  ## The plan's line for `path` (`<action>  <path>  (<detail>)`), stripped;
  ## "" when the plan has none.
  for line in r.both.splitLines():
    let item = line.strip()
    if item.contains("  " & path & "  ") or item.endsWith("  " & path):
      return item

proc recorded(sb: ProfileSandbox; target: string): GeneratedFile =
  ## The active generation's file record for `target` (a default record,
  ## with an empty path, when it has none).
  let pointer = readPointerFile(pointerPath(sb.stateDir,
    readCurrentGenerationId(sb.stateDir)))
  var store = openStore(sb.storeRoot)
  defer: store.close()
  var key: PrefixIdBytes
  for i in 0 ..< 32:
    key[i] = pointer.activationManifestDigest[i]
  for gf in decodeManifestBytes(readCasBlob(store, key)).generatedFiles:
    if gf.absoluteOutputPath == target:
      return gf

proc readTarget(path: string): string =
  if fileExists(extendedPath(path)): readFile(extendedPath(path))
  else: "<absent>"

proc applyCopies(sb: ProfileSandbox; label: string):
    tuple[foo, bar: string] =
  ## The first apply: `stow/p/.foo` holding `Original` and `stow/p/.bar`
  ## holding `Unchanged`, both copied into `$HOME`. Returns their targets.
  sb.writeProfileFile("stow/p/.foo", Original)
  sb.writeProfileFile("stow/p/.bar", Unchanged)
  let first = sb.runRepro(["home", "apply"], extraEnv = CopyMode)
  show(label & ": first apply", first)
  require first.exitCode == 0
  result = (foo: sb.homeDir / ".foo", bar: sb.homeDir / ".bar")
  check readTarget(result.foo) == Original
  check readTarget(result.bar) == Unchanged
  # The copy branch was taken: regular files, recorded as copies of their
  # sources. Otherwise nothing below exercises a copy.
  for (target, rel) in [(result.foo, ".foo"), (result.bar, ".bar")]:
    check not symlinkExists(extendedPath(target))
    let rec = sb.recorded(target)
    check rec.ownershipPolicy == gfoStowCopy
    check rec.stowSource == sb.profileDir / "stow" / "p" / rel

suite "stow: a copy follows its source":

  test "e2e_stow_copy_is_recopied_when_its_source_changes":
    let sb = newProfileSandbox("stow-copy-recopy", PlainProfile)
    defer: sb.dispose()
    let (foo, bar) = sb.applyCopies("recopy")
    let genA = readCurrentGenerationId(sb.stateDir)
    # A copy that is deleted and written again gets a new modification
    # time; this one must keep the old one.
    let barTime = fromUnix(1_000_000_000)
    setLastModificationTime(extendedPath(bar), barTime)

    sb.writeProfileFile("stow/p/.foo", Edited)
    let plan = sb.runRepro(["home", "apply", "--plan"], extraEnv = CopyMode)
    show("recopy: plan after the source edit", plan)
    check plan.exitCode == 0
    check "0 drift(s)" in plan.both
    check plan.planItem(foo).startsWith("link  ")
    check "would replace the copy the current generation recorded" in
      plan.planItem(foo)
    check plan.planItem(bar).startsWith("cache-hit  ")

    let second = sb.runRepro(["home", "apply"], extraEnv = CopyMode)
    show("recopy: apply after the source edit", second)
    check second.exitCode == 0
    check "refused to clobber pre-existing target" notin second.both
    check readTarget(foo) == Edited
    check not symlinkExists(extendedPath(foo))
    check readCurrentGenerationId(sb.stateDir) != genA
    check sb.recorded(foo).ownershipPolicy == gfoStowCopy
    check readTarget(bar) == Unchanged
    check getLastModificationTime(extendedPath(bar)) == barTime

    # The new generation recorded the new copy: applying again finds every
    # recorded digest on disk and changes nothing.
    let third = sb.runRepro(["home", "apply"], extraEnv = CopyMode)
    show("recopy: apply again", third)
    check third.exitCode == 0
    check "no-op: generation matches; verified " in third.both
    check readTarget(foo) == Edited

  test "e2e_edited_stow_copy_is_still_drift":
    let sb = newProfileSandbox("stow-copy-edited", PlainProfile)
    defer: sb.dispose()
    let (foo, bar) = sb.applyCopies("edited")
    let genA = readCurrentGenerationId(sb.stateDir)

    # The user edits the copy itself; its source is unchanged.
    writeFile(extendedPath(foo), UsersOwn)
    let unchangedSource = sb.runRepro(["home", "apply"], extraEnv = CopyMode)
    show("edited: apply, source unchanged", unchangedSource)
    check unchangedSource.exitCode != 0
    check "refused to clobber pre-existing target" in unchangedSource.both
    check readTarget(foo) == UsersOwn

    # The source changes too. The copy is still not the one the generation
    # recorded, so it is still the user's.
    sb.writeProfileFile("stow/p/.foo", Edited)
    let plan = sb.runRepro(["home", "apply", "--plan"], extraEnv = CopyMode)
    show("edited: plan after the source edit", plan)
    check "1 drift(s)" in plan.both
    check plan.planItem(foo).startsWith("conflict-drift  ")
    check plan.planItem(bar).startsWith("cache-hit  ")
    let changedSource = sb.runRepro(["home", "apply"], extraEnv = CopyMode)
    show("edited: apply after the source edit", changedSource)
    check changedSource.exitCode != 0
    check "refused to clobber pre-existing target" in changedSource.both
    check readTarget(foo) == UsersOwn
    check readCurrentGenerationId(sb.stateDir) == genA

    let reconciled = sb.runRepro(["home", "apply", "--reconcile-drift"],
      extraEnv = CopyMode)
    show("edited: apply --reconcile-drift", reconciled)
    check reconciled.exitCode == 0
    check readTarget(foo) == Edited
    check readTarget(bar) == Unchanged
