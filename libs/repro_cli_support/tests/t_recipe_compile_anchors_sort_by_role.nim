## The recipe-relative provider compile lists its relocation anchors in the
## same order on every host.
##
## The anchors are part of the compile's argv (`--anchor`, the recipe's
## anchor define, the `-ffile-prefix-map` list), so their order is part of
## the edge's portable key and of the identity directory named from it
## (Edge-Derived-Identities.md §7.2 step 2). Sorted by physical path, two
## hosts whose checkouts compare the other way against the fixed system roots
## listed them in a different order: a reprobuild checkout under `/home`
## sorts its library directories before `/lib`, one under `/srv` after
## `/sys`. Both hosts then computed different keys for the same compile, and
## neither could be served the other's.
##
## The property: two hosts whose checkout roots differ (and sort on opposite
## sides of the system roots) get anchor lists that are equal once each
## host's checkout root is replaced by one name. Negative control: the same
## comparison between two hosts whose LIBRARY SETS differ finds a difference,
## so the comparison can see a change in the list.
##
## MOCK POLICY: none. The anchors are computed by the production procedure
## from paths that need not exist: it reads no directory for them.

import std/[strutils, unittest]
import repro_cli_support

const
  Libraries = ["io-mon/src", "nim-cli-spec/src", "nim-entrypoints/src",
    "reprobuild/libs/repro_core/src", "reprobuild/libs/repro_project_dsl/src"]
    ## Library directories under the checkout root, as the compile's
    ## `--path:` options name them.

proc anchorsAt(root: string; libraries: openArray[string]): seq[string] =
  ## The anchors of a compile whose workspace is checked out at `root`:
  ## its project, its engine binary and its libraries all under `root`.
  var command: seq[string] = @[]
  for library in libraries:
    command.add("--path:" & root & "/" & library)
  recipeCompileRelocationAnchors(root & "/project",
    root & "/reprobuild/build/bin/reprobuild", "",
    compileCommand = command, operatorHomeAnchors = false)

proc spelled(anchors: openArray[string]; root: string): seq[string] =
  ## `anchors` with the host's checkout root replaced by `<root>`.
  for anchor in anchors:
    result.add(if anchor == root or anchor.startsWith(root & "/"):
                 "<root>" & anchor[root.len .. ^1]
               else: anchor)

suite "the recipe compile's anchors are ordered the same on every host":
  test "checkouts on opposite sides of the system roots list them alike":
    # `/home/...` sorts between `/etc` and `/lib`; `/srv/...` between
    # `/sbin` and `/sys`.
    let a = "/home/u/ws"
    let b = "/srv/deeper/still/ws"
    let atA = anchorsAt(a, Libraries).spelled(a)
    let atB = anchorsAt(b, Libraries).spelled(b)
    checkpoint("host a: " & atA.join(" "))
    checkpoint("host b: " & atB.join(" "))
    # Every library is anchored, so the comparison covers them.
    for library in Libraries:
      check ("<root>/" & library) in atA
    check atA == atB

  test "negative control: a different library set is a different list":
    let a = "/home/u/ws"
    let b = "/srv/deeper/still/ws"
    let atA = anchorsAt(a, Libraries).spelled(a)
    let atB = anchorsAt(b, Libraries[0 .. ^2]).spelled(b)
    check atA != atB
