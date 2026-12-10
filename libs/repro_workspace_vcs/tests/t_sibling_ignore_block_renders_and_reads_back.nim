## The managed block of `.git/info/exclude`, as `renderSiblingIgnoreFile`
## writes it and `managedEntriesIn` reads it back:
##
## * a file that did not exist starts with git's own default exclude header;
## * a file that did exist keeps every line outside the block, loses its
##   trailing blank lines, and gets exactly one blank line before the block;
## * rendering is a fixed point -- rendering the rendered file again with the
##   same entries changes nothing;
## * reading the block back yields the entries, never the banner comments.
##
## And `collectSiblingIgnoreEntries` never turns a declared `.` (the
## workspace root itself) into an entry.

import std/[os, osproc, sequtils, strutils, tempfiles, unittest]

import sibling_ignores

const entries = ["/app/", "/libs/linked", "/repro-workspace.local.toml"]

proc git(cwd: string; args: varargs[string]): string =
  var cmd = "git -C " & quoteShell(cwd)
  for a in args: cmd.add(" " & quoteShell(a))
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output
  output.strip()

suite "sibling ignore block":
  test "a new file starts with git's default header, then the block":
    let rendered = renderSiblingIgnoreFile("", false, entries)
    var want = @GitDefaultExcludeHeader
    want.add("")
    want.add(SiblingIgnoreBeginMarker)
    want.add(@SiblingIgnoreBannerLines)
    want.add(@entries)
    want.add(SiblingIgnoreEndMarker)
    check rendered == want.join("\n") & "\n"

  test "an existing file keeps its own lines, sheds trailing blanks and re-renders to itself":
    let previous = "# mine\n*.swp\n\n\n\n"
    let rendered = renderSiblingIgnoreFile(previous, true, entries)
    check rendered.startsWith("# mine\n*.swp\n\n" & SiblingIgnoreBeginMarker & "\n")
    check renderSiblingIgnoreFile(rendered, true, entries) == rendered
    let twice = renderSiblingIgnoreFile(renderSiblingIgnoreFile(rendered, true,
      @["/other/"]), true, entries)
    check twice == rendered

  test "reading the block back yields the entries and not the banner":
    let rendered = renderSiblingIgnoreFile("# mine\n", true, entries)
    check managedEntriesIn(rendered) == @entries
    check managedEntriesIn("# mine\n/not-managed/\n").len == 0

  test "a declared '.' is the workspace root, never an entry":
    let scratch = createTempDir("sibling-ignore-block-", "")
    defer: removeDir(scratch)
    discard git(scratch, "init", "-q", "-b", "main")
    createDir(scratch / "app")
    let found = collectSiblingIgnoreEntries(findExe("git"), scratch,
      [".", "./", "app", ""])
    check "/app/" in found
    check found.count("/app/") == 1
    for entry in found:
      checkpoint(entry)
      check entry notin ["/./", "/", "//", "/.", "/../"]
