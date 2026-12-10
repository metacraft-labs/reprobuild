## An observed READ of a symbolic link that does not resolve carries WHY it
## does not (`readIdentityOf`: absent, a loop, denied, or an errno): a link
## whose target chain loops and the same link once the chain dangles are
## different inputs, so a record made with one is not served with the other.
##
## Real links in a temp dir; the digest function is never reached for a
## link that does not resolve.

import std/[os, strutils, tempfiles, unittest]
import repro_local_store/input_identity

let noDigest: ContentDigestFn = proc (path: string): string = ""

suite "a link that loops is not a link that dangles":

  test "the unresolved reason is part of the read's identity":
    when not defined(posix):
      skip()
    else:
      let dir = createTempDir("repro-link-reason-", "")
      defer: removeDir(dir)
      let link = dir / "link"
      createSymlink("hop", link)
      createSymlink("link", dir / "hop") # link -> hop -> link
      let looping = readIdentityOf(link, noDigest)
      check entryFactsAt(link).unresolvedReason == "loop"
      check "loop" in looping
      removeFile(dir / "hop") # link -> hop (missing)
      let dangling = readIdentityOf(link, noDigest)
      check entryFactsAt(link).unresolvedReason == "absent"
      check looping != dangling
