## A `.github/sibling-repos` entry is read the way the shared `clone-siblings`
## action reads it: a `#` comment runs to the end of its line wherever it
## starts, and a line may hold several whitespace-separated entries.
##
## The regression: codetracer-visual-replay's line
## `nim-stackable-hooks=0731…  # on nim-stackable-hooks@agents: …` was read
## as pinning the revision `0731…  # on nim-stackable-hooks@agents: …`, and
## the pre-push gate of every repository compiling against that tree refused
## its sibling as lacking a revision "never fetched". The reference reader is
## metacraft-github-actions `clone-siblings/clone-siblings.sh`, which strips
## `${_line%%#*}` and then splits the rest on whitespace; the spec names it
## the single approved mechanism for sibling revisions
## (CI-Dev-Env-Actions-And-Workspace-Alignment.md §Sibling-revision
## resolution).
##
## A pure routine over text, so the fixtures are text. No mocks.

import std/unittest

import repro_core/sibling_source_policy

const
  PinHooks = "07319306758cf608e664fe9e64ab7e0bed5ca186"
  PinGset = "88de09a62b23aaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  PinQueue = "b1c32599f9cd671b150f68de2b21bdc9ae0c42be"
  PinCommented = "c34e3252d413361a0f250d8921e00c119d30e114"

# One line per shape the reference reader accepts. The real case is first,
# verbatim apart from its revision's neighbours.
const siblingRepos =
  "# A comment that fills its line.\n" &
  "nim-stackable-hooks=" & PinHooks &
    "  # on nim-stackable-hooks@agents: the revision tests.yml and " &
    "benchmark.yml pin\n" &
  "\n" &
  "   # an indented comment-only line, naming commented=" & PinCommented &
    "\n" &
  "nim-shm-gset=" & PinGset & " io-mon=dev\tcodetracer\n" &
  "nim-shm-queue!=" & PinQueue & "#no space before the comment\r\n" &
  "runquota=agents # a branch, with a comment\n" &
  "bare-only # no ref: clone-siblings resolves it from repro.lock\n"

proc pin(name: string): string =
  pinnedSiblingRevisionIn("", [], siblingRepos, name)

suite "a .github/sibling-repos value is the token after `=`, without its comment":
  test "a trailing comment is not part of the revision (the observed line)":
    check pin("nim-stackable-hooks") == PinHooks
    let checked = pinnedSiblingRevisionCheckedIn("", [], siblingRepos,
      "nim-stackable-hooks")
    check checked.pin == PinHooks
    check checked.rejected == ""
    check checked.source == ".github/sibling-repos"

  test "a line holding two entries yields each, with its own value":
    check pin("nim-shm-gset") == PinGset
    check pin("io-mon") == "dev"

  test "`name!=ref` pins too, and a comment with no space before it is cut":
    check pin("nim-shm-queue") == PinQueue

  test "a branch name is a value, without the comment after it":
    check pin("runquota") == "agents"

  test "a comment-only line pins nothing, even when it reads like an entry":
    check pin("commented") == ""

  test "a bare name pins nothing here; repro.lock is its record":
    check pin("codetracer") == ""
    check pin("bare-only") == ""

  test "the entries, with the offsets a writer replaces values at":
    let entries = siblingReposEntries(siblingRepos)
    var names: seq[string]
    for e in entries:
      names.add(e.name)
      if e.hasRef:
        check siblingRepos[e.refStart ..< e.refStart + e.reference.len] ==
          e.reference
      else:
        check e.refStart == -1
        check e.reference == ""
    check names == @["nim-stackable-hooks", "nim-shm-gset", "io-mon",
      "codetracer", "nim-shm-queue", "runquota", "bare-only"]
    for e in entries:
      check e.acknowledged == (e.name == "nim-shm-queue")
      check e.hasRef == (e.name notin ["codetracer", "bare-only"])
    check entries[0].line == 2
    check entries[4].line == 6
