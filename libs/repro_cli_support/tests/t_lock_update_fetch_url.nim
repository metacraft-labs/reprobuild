## `repro lock update` judges the direction of a move with no checkout in a
## blob-less mirror fetched from the url the lock records
## (`lockUpdateFetchUrl`). A branch-following flake input is recorded as a
## `github:` reference, which git cannot fetch: handed verbatim it read
## `github:metacraft-labs/runquota` as an ssh host named `github`, so the
## mirror could not be made and a forward move of reprobuild's `runquota-src`
## was refused as "relation unknown".

import std/unittest

import repro_cli_support

suite "the url a lock update fetches its mirror from":
  test "a github: flake reference is the forge's https url":
    check lockUpdateFetchUrl("github:metacraft-labs/runquota") ==
      "https://github.com/metacraft-labs/runquota"
    check lockUpdateFetchUrl("github:metacraft-labs/runquota/agents") ==
      "https://github.com/metacraft-labs/runquota"
    check lockUpdateFetchUrl(
      "github:metacraft-labs/reprobuild-packages/28243245d7c7cfe7f52d3bfc3d8e5a586f144b8e") ==
      "https://github.com/metacraft-labs/reprobuild-packages"
    check lockUpdateFetchUrl("github:owner/repo?ref=main") ==
      "https://github.com/owner/repo"

  test "a gitlab: flake reference likewise":
    check lockUpdateFetchUrl("gitlab:group/project/branch") ==
      "https://gitlab.com/group/project"

  test "other urls are unchanged, and git+ loses its prefix and query":
    check lockUpdateFetchUrl("https://github.com/metacraft-labs/io-mon") ==
      "https://github.com/metacraft-labs/io-mon"
    check lockUpdateFetchUrl("file:///tmp/beta.git") == "file:///tmp/beta.git"
    check lockUpdateFetchUrl("git+https://github.com/o/r?ref=dev") ==
      "https://github.com/o/r"
    check lockUpdateFetchUrl("github:incomplete") == "github:incomplete"
