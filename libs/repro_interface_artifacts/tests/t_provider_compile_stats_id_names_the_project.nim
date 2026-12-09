## A provider compile's RunQuota command stats id names the project whose
## recipe it compiles.
##
## THE DEFECT. Every provider compile on a host sent the one id
## `repro provider compile edge`, whatever the project. RunQuota learns one
## memory peak per command stats id and caps a run at a multiple of it, so a
## project's recipe compile was judged against the largest peak any project's
## provider compile had reached on that host, and a larger provider that grew
## past it was killed.
##
## THE PROPERTY. `providerCompileStatsId` (the id all three provider-compile
## constructors send) is `repro provider compile edge@<project>`, where the
## project is the name of the directory holding the recipe:
##
##   * two projects get different ids;
##   * the same project checked out under two different workspaces gets the
##     same id, so the peak is learned once per project, not per checkout;
##   * the id never exceeds RunQuota's limit for a command stats id, and two
##     long project names that share a prefix still get different ids.
##
## FALSIFYING MUTATION: returning `ProviderCompileStatsIdBase` for every
## recipe (the previous behaviour) fails the first case.
##
## MOCK POLICY - none. Real recipe files in real temporary directories, and
## RunQuota's own protocol constant for the limit.

import std/[os, strutils, tempfiles, unittest]

import runquota_protocol
import repro_interface_artifacts/provider_compile_stats_id

proc recipeIn(root: string; parts: varargs[string]): string =
  ## Writes a `repro.nim` under `root/parts...` and returns its path.
  var dir = root
  for part in parts:
    dir = dir / part
  createDir(dir)
  result = dir / "repro.nim"
  writeFile(result, "# fixture recipe\n")

suite "a provider compile's command stats id names its project":
  let scratch = createTempDir("repro-provider-stats-id-", "")
  defer: removeDir(scratch)

  test "two projects get different ids":
    let app = recipeIn(scratch, "ws-a", "app")
    let lib = recipeIn(scratch, "ws-a", "lib-b")
    check providerCompileStatsId(app) == ProviderCompileStatsIdBase & "@app"
    check providerCompileStatsId(lib) == ProviderCompileStatsIdBase & "@lib-b"
    check providerCompileStatsId(app) != providerCompileStatsId(lib)

  test "the same project in two checkouts gets the same id":
    let first = recipeIn(scratch, "ws-a", "reprobuild")
    let second = recipeIn(scratch, "elsewhere", "ws-b", "reprobuild")
    check first != second
    check providerCompileStatsId(first) == providerCompileStatsId(second)
    check providerCompileStatsId(first) ==
      ProviderCompileStatsIdBase & "@reprobuild"

  test "a relative recipe path names the same project":
    let absolute = recipeIn(scratch, "ws-c", "nim-cli-spec")
    let previous = getCurrentDir()
    setCurrentDir(scratch / "ws-c")
    defer: setCurrentDir(previous)
    check providerCompileStatsId("nim-cli-spec" / "repro.nim") ==
      providerCompileStatsId(absolute)
    setCurrentDir(scratch / "ws-c" / "nim-cli-spec")
    check providerCompileStatsId("repro.nim") ==
      providerCompileStatsId(absolute)

  test "the id stays within RunQuota's limit and long names stay distinct":
    let longA = recipeIn(scratch, "ws-d", repeat('a', 60) & "-one")
    let longB = recipeIn(scratch, "ws-d", repeat('a', 60) & "-two")
    let idA = providerCompileStatsId(longA)
    let idB = providerCompileStatsId(longB)
    check idA.len <= MaxCommandStatsIdBytes
    check idB.len <= MaxCommandStatsIdBytes
    check idA.startsWith(ProviderCompileStatsIdBase & "@aaaa")
    check idA != idB
    # Stable: the same name gives the same shortened id.
    check providerCompileStatsId(longA) == idA

  test "a name that just fits is kept; one byte more is shortened":
    # The room a name has after `<base>@`.
    let room = MaxProviderCompileStatsIdBytes -
      ProviderCompileStatsIdBase.len - 1
    let fits = recipeIn(scratch, "ws-f", repeat('b', room))
    check providerCompileStatsId(fits) ==
      ProviderCompileStatsIdBase & "@" & repeat('b', room)
    let over = recipeIn(scratch, "ws-f", repeat('b', room + 1))
    let shortened = providerCompileStatsId(over)
    check shortened.len == MaxProviderCompileStatsIdBytes
    check shortened.startsWith(ProviderCompileStatsIdBase & "@bbbb")
    check shortened[^9] == '~'

  test "bytes outside the safe set are replaced":
    let odd = recipeIn(scratch, "ws-e", "my project\xC3\xA9")
    let id = providerCompileStatsId(odd)
    check id == ProviderCompileStatsIdBase & "@my_project__"
    require id.len > ProviderCompileStatsIdBase.len + 1
    for ch in id[ProviderCompileStatsIdBase.len + 1 .. ^1]:
      check ch in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '+', '-'}
