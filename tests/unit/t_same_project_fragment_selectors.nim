import std/[os, strutils, tempfiles, unittest]

import repro_cli_support

suite "same-project fragment selection":
  var root, project, other, previousDir: string

  setup:
    previousDir = getCurrentDir()
    root = createTempDir("repro-fragment-selectors-", "")
    project = root / "project"
    other = root / "other"
    createDir(project)
    createDir(other)
    writeFile(project / "repro.nim", "discard\n")
    writeFile(other / "repro.nim", "discard\n")
    setCurrentDir(project)

  teardown:
    setCurrentDir(previousDir)
    removeDir(root)

  test "omitted targets retain default selection":
    let selected = parseAndResolveSelectors([], "repro build")
    check selected.targetWasOmitted
    check selected.target == ""
    check selected.extraNameSelectors.len == 0

  test "named target union remains unchanged":
    let selected = parseAndResolveSelectors(["alpha", "beta"], "repro build")
    # Anchored on the project file, so a sibling ``alpha.nim`` could not turn
    # it into the legacy ``<dir>#<module>`` form.
    check selected.target == "." / "repro.nim" & "#alpha"
    check selected.extraNameSelectors == @["beta"]
    check not selected.targetWasOmitted

  test "two collection members share one project anchor":
    let selected = parseAndResolveSelectors([".#test#alpha", ".#test#beta"], "repro build")
    check selected.target == ".#test#alpha"
    check selected.extraNameSelectors == @["test#beta"]

  test "relative and absolute spellings resolve to the same project":
    let selected = parseAndResolveSelectors(["./#test#alpha", project & "#test#beta"], "repro build")
    check selected.target == "./#test#alpha"
    check selected.extraNameSelectors == @["test#beta"]

  test "duplicate member selectors do not add another closure":
    let selected = parseAndResolveSelectors(
      [".#test#alpha", "./#test#alpha", ".#test#beta", "./#test#beta"], "repro build")
    check selected.target == ".#test#alpha"
    check selected.extraNameSelectors == @["test#beta"]

  test "fragment selectors compose with names in either position":
    let selected = parseAndResolveSelectors(
      ["gamma", ".#test#alpha", ".#test#beta", "delta"], "repro build")
    check selected.target == ".#test#alpha"
    check selected.extraNameSelectors == @["test#beta", "delta", "gamma"]

  test "watch uses the same collection member union":
    let selected = parseAndResolveSelectors([".#test#alpha", ".#test#beta"], "repro watch")
    check selected.target == ".#test#alpha"
    check selected.extraNameSelectors == @["test#beta"]

  test "different projects are still rejected":
    expect ValueError:
      discard parseAndResolveSelectors([".#test#alpha", other & "#test#beta"], "repro build")

  test "different legacy module fragments are still rejected":
    writeFile(project / "alpha.nim", "discard\n")
    writeFile(project / "beta.nim", "discard\n")
    expect ValueError:
      discard parseAndResolveSelectors([".#alpha", ".#beta"], "repro build")

  test "unselected second roots cannot silently widen a selection":
    expect ValueError:
      discard parseAndResolveSelectors([".#test#alpha", "."], "repro build")

  test "explicit project files retain action fragments when unioned":
    for projectFile in ["repro.nim", "reprobuild.nim"]:
      if projectFile == "reprobuild.nim":
        moveFile(project / "repro.nim", project / projectFile)
      let anchor = project / projectFile & "#alpha"
      let selected = parseAndResolveSelectors(
        [anchor, ".#beta"], "repro build")
      check selected.target == anchor
      check selected.extraNameSelectors == @["beta"]

  test "non-project file fragments retain legacy module semantics":
    writeFile(project / "legacy.nim", "discard\n")
    expect ValueError:
      discard parseAndResolveSelectors(
        [project / "legacy.nim" & "#alpha", ".#beta"], "repro build")

  # CLI/build.md §"Target Selection". A bare action id containing `.` is a
  # path by spelling. One such id was refused as a path naming nothing; two
  # were compared as anchors first and refused as "different projects",
  # advising separate invocations, which is false of the input. Every path
  # selector is now checked before the anchors are compared, and a dotted
  # bare word's refusal names the `.#<id>` spelling that selects the action.

  proc refusal(selectors: openArray[string]): string =
    try:
      discard parseAndResolveSelectors(selectors, "repro build")
    except ValueError as err:
      return err.msg
    "no refusal"

  test "two dotted action ids are refused as the first missing path":
    let message = refusal(["a.b", "c.d"])
    checkpoint(message)
    check "path selector 'a.b' names no file or directory" in message
    check "write '.#a.b'" in message
    check "same project" notin message

  test "a missing second path is named, not blamed as another project":
    let message = refusal([".#a.b", "c.d"])
    checkpoint(message)
    check "path selector 'c.d' names no file or directory" in message
    check "write '.#c.d'" in message
    check "same project" notin message

  test "a missing path spelled with a separator gets no fragment hint":
    let message = refusal(["./a.b", "./c.d"])
    checkpoint(message)
    check "path selector './a.b' names no file or directory" in message
    check ".#" notin message
    check "same project" notin message

  test "a single dotted action id names the fragment spelling":
    let message =
      try:
        discard buildLockProjectDir("a.b")
        "no refusal"
      except ValueError as err:
        err.msg
    checkpoint(message)
    check "path selector 'a.b' names no file or directory" in message
    check "write '.#a.b'" in message

  test "dotted action ids spelled as fragments build their union":
    let selected = parseAndResolveSelectors([".#a.b", ".#c.d"], "repro build")
    check selected.target == ".#a.b"
    check selected.extraNameSelectors == @["c.d"]

  test "existing paths in different projects keep the same-project refusal":
    let message = refusal([".#a.b", other & "#c.d"])
    checkpoint(message)
    check "same project" in message
