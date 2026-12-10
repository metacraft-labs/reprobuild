## `checkoutLinkRefusal`: a command never writes to a checkout through a
## symbolic link. No directory from the workspace root down to the checkout
## may be a link, and neither may the checkout path itself unless the caller
## is a clone (`linkAtTarget = false`), whose cleanup removes a link there and
## never follows it. The workspace root as spelled is the operator's: a root
## reached through a link of the operator's own is not refused.
##
## Also the two names the clone and fetch executors build:
## `cloneStagingPath` (a hidden sibling named after the target) and
## `branchFetchRefspec` (a forced refspec for exactly one branch).

import std/[os, osproc, strutils, tempfiles, unittest]

import git_actions

proc git(cwd: string; args: varargs[string]): string =
  var cmd = "git -C " & quoteShell(cwd) &
    " -c user.name=t -c user.email=t@t.invalid -c commit.gpgsign=false"
  for a in args: cmd.add(" " & quoteShell(a))
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output
  output.strip()

suite "checkout links":
  test "a link above the checkout is refused by name":
    let scratch = createTempDir("checkout-link-", "")
    defer: removeDir(scratch)
    let ws = scratch / "ws"
    createDir(ws)
    createDir(scratch / "outside" / "repo")
    createSymlink(scratch / "outside", ws / "vendor")
    check checkoutLinkRefusal(ws / "vendor" / "repo", ws) ==
      ws / "vendor" & " is a symbolic link (or junction)"

  test "a link AT the checkout is refused, except to a clone":
    let scratch = createTempDir("checkout-link-", "")
    defer: removeDir(scratch)
    let ws = scratch / "ws"
    createDir(ws)
    createDir(scratch / "elsewhere")
    createSymlink(scratch / "elsewhere", ws / "app")
    check checkoutLinkRefusal(ws / "app", ws) ==
      ws / "app" & " is a symbolic link (or junction)"
    check checkoutLinkRefusal(ws / "app", ws, linkAtTarget = false) == ""

  test "real directories all the way down are accepted, also below a workspace root spelled through the operator's link":
    let scratch = createTempDir("checkout-link-", "")
    defer: removeDir(scratch)
    let ws = scratch / "ws"
    createDir(ws / "libs" / "repo")
    check checkoutLinkRefusal(ws / "libs" / "repo", ws) == ""
    createSymlink(ws, scratch / "ws-link")
    check checkoutLinkRefusal(scratch / "ws-link" / "libs" / "repo",
      scratch / "ws-link") == ""

  test "the refusal message states the fact, the rule and the remedy":
    let msg = checkoutLinkRefusalMessage("fast-forwarding", "/ws/vendor/repo",
      "/ws/vendor is a symbolic link (or junction)", "`repro sync`")
    check msg.startsWith("REFUSED: not fast-forwarding /ws/vendor/repo: " &
      "/ws/vendor is a symbolic link (or junction); ")
    check "Nothing was changed." in msg
    check msg.endsWith("then re-run `repro sync`.")

  test "a clone stages in a hidden sibling named after its target":
    check cloneStagingPath("/ws/libs/repo") == "/ws/libs/.repo.repro-clone-staging"

  test "the branch refspec is forced, so a rewritten upstream branch still refreshes":
    check branchFetchRefspec("origin", "main") ==
      "+refs/heads/main:refs/remotes/origin/main"
    # A rewritten upstream branch still refreshes its remote-tracking ref.
    let scratch = createTempDir("checkout-refspec-", "")
    defer: removeDir(scratch)
    let upstream = scratch / "upstream"
    createDir(upstream)
    discard git(upstream, "init", "-q", "-b", "main")
    writeFile(upstream / "f", "1\n")
    discard git(upstream, "add", "f")
    discard git(upstream, "commit", "-q", "-m", "one")
    discard git(upstream, "branch", "other")
    let clone = scratch / "clone"
    discard git(scratch, "clone", "-q", upstream, clone)
    discard git(upstream, "commit", "-q", "--amend", "-m", "rewritten")
    let rewritten = git(upstream, "rev-parse", "HEAD")
    discard git(clone, "fetch", "-q", "origin",
      branchFetchRefspec("origin", "main"))
    check git(clone, "rev-parse", "refs/remotes/origin/main") == rewritten
