## The completion files ``repro-completion-files`` writes
## (``repro_project_dsl/completion_files``): their names, the entry word taken
## from the built binary's Executable Protocol Note, and the scripts
## themselves.
##
## * a binary whose note lists ``complete-request/1`` gives
##   ``--exec-protocol=complete-request/1``; one whose note lists other
##   protocols, or none (the note of a nim-entrypoints program built with
##   ``main`` alone), and one that carries no note at all, get no files, and
##   files an earlier run wrote are removed; no file calls clispec's
##   ``__complete``;
## * a binary that cannot be read fails instead of writing nothing as if it
##   had no note;
## * each script is clispec's ``cliCompletionScript`` for that shell, program
##   and word, byte for byte, written under the release's file names;
## * the producer's command line: its usage errors exit 2, a bad program
##   name or an unreadable binary exits 1 and writes nothing.
##
## The notes are read with nim-exec-protocols' own reader, the one the
## producer program passes ``runProducer``. The "binaries" are small files
## holding a note as text, which the reader finds by its scan (an image
## format the reader parses is not what this module decides); the
## integration test `test_cs_m14_package_build_generates_completion_files`
## reads the notes of real built programs. No mocks otherwise: the module is
## called directly, against a scratch directory.

import std/[os, strutils, tempfiles, unittest]

import clispec/[completion, completion_scripts, parser]
import exec_protocols/reader
import repro_project_dsl/completion_files

const
  DescribedNote = "exec-protocols/1\ncomplete-request/1\n" &
    "completion-script/1\nhelp-json/1\nconfig-schema/1\n\n"
    ## The note of a program whose build enables nim-entrypoints'
    ## self-description entries.
  OtherNote = "exec-protocols/1\nhelp-json/1\n\n"
    ## A note that lists protocols, but not a completion request.
  EmptyNote = "exec-protocols/1\n\n"
    ## The note of a nim-entrypoints program built with ``main`` alone.

proc noteCompletion(binary: string): NoteCompletion =
  ## What the producer program passes ``runProducer``
  ## (``apps/repro-completion-files``).
  let note = readExecProtocols(binary)
  if note.answers(CompleteRequestProtocol): ncListed
  elif note.documents.len > 0: ncUnlisted
  else: ncNoNote

proc scratchDir(): string =
  createTempDir("t-completion-files-", "")

proc fakeBinary(dir, name, note: string): string =
  ## A file holding ``note`` between other bytes, as an image carries it.
  result = dir / name
  writeFile(result, "\x7fnot-an-image\0" & note & "\0trailing bytes\n")

suite "t_completion_files":

  test "the files are named as the release names repro's":
    check completionFileNames("tool") ==
      @["tool.bash", "_tool", "tool.fish", "tool.ps1"]
    check completionFileName(cshZsh, "my-prog") == "_my-prog"

  test "the entry word follows the note's complete-request/1":
    check completionEntryOf(ncListed) == "--exec-protocol=complete-request/1"
    check completionEntryOf(ncUnlisted) == ""
    check completionEntryOf(ncNoNote) == ""
    let dir = scratchDir()
    defer: removeDir(dir)
    check noteCompletion(fakeBinary(dir, "described", DescribedNote)) ==
      ncListed
    check noteCompletion(fakeBinary(dir, "other", OtherNote)) == ncUnlisted
    check noteCompletion(fakeBinary(dir, "empty", EmptyNote)) == ncUnlisted
    check noteCompletion(fakeBinary(dir, "none", "")) == ncNoNote

  test "each script is clispec's, byte for byte":
    let entry = ProtocolCompletionEntry
    let scripts = completionScripts("tool", entry)
    check scripts.len == 4
    for i, shell in CompletionShells:
      check scripts[i].fileName == completionFileName(shell, "tool")
      check scripts[i].text == cliCompletionScript(shell, "tool",
        options = CliOptions(completionEntry: entry))
      check entry in scripts[i].text

  test "the producer writes the four files, by the binary's note":
    let dir = scratchDir()
    defer: removeDir(dir)
    let described = fakeBinary(dir, "described", DescribedNote)
    check runProducer(["--program=tool", "--binary=" & described,
      "--out-dir=" & dir / "a"], noteCompletion) == 0
    for (name, text) in completionScripts("tool", ProtocolCompletionEntry):
      check readFile(dir / "a" / name) == text
      check DefaultCompletionEntry notin text

  test "a note without complete-request/1 gets no files, and loses old ones":
    let dir = scratchDir()
    defer: removeDir(dir)
    for (label, note) in [("other", OtherNote), ("empty", EmptyNote)]:
      let binary = fakeBinary(dir, "bin-" & label, note)
      check runProducer(["--program=tool", "--binary=" & binary,
        "--out-dir=" & dir / label], noteCompletion) == 0
      for name in completionFileNames("tool"):
        checkpoint(label & " " & name)
        check not fileExists(dir / label / name)
    # Files an earlier run wrote for the same program would still call the
    # old word: they are removed, and a neighbour's file is left alone.
    let stale = dir / "stale"
    let described = fakeBinary(dir, "described", DescribedNote)
    check runProducer(["--program=tool", "--binary=" & described,
      "--out-dir=" & stale], noteCompletion) == 0
    writeFile(stale / "other.bash", "kept")
    check runProducer(["--program=tool",
      "--binary=" & fakeBinary(dir, "main-only", EmptyNote),
      "--out-dir=" & stale], noteCompletion) == 0
    for name in completionFileNames("tool"):
      check not fileExists(stale / name)
    check readFile(stale / "other.bash") == "kept"

  test "a binary without a note gets no files, and loses old ones":
    let dir = scratchDir()
    defer: removeDir(dir)
    let bare = fakeBinary(dir, "bare", "")
    check runProducer(["--program=tool", "--binary=" & bare,
      "--out-dir=" & dir / "none"], noteCompletion) == 0
    for name in completionFileNames("tool"):
      checkpoint("none " & name)
      check not fileExists(dir / "none" / name)
    # The files an earlier reprobuild wrote for such a binary call clispec's
    # ``__complete``: removed, and a neighbour's file is left alone.
    let stale = dir / "stale"
    writeCompletionFiles("tool", DefaultCompletionEntry, stale)
    writeFile(stale / "other.bash", "kept")
    check runProducer(["--program=tool", "--binary=" & bare,
      "--out-dir=" & stale], noteCompletion) == 0
    for name in completionFileNames("tool"):
      checkpoint("stale " & name)
      check not fileExists(stale / name)
    check readFile(stale / "other.bash") == "kept"

  test "usage errors exit 2; a bad name or binary exits 1 and writes nothing":
    let dir = scratchDir()
    defer: removeDir(dir)
    let binary = fakeBinary(dir, "described", DescribedNote)
    check runProducer([], noteCompletion) == 2
    check runProducer(["--program=tool"], noteCompletion) == 2
    check runProducer(["--program=tool", "--out-dir=" & dir],
      noteCompletion) == 2
    check runProducer(["--program=tool", "--binary=" & binary,
      "--out-dir=" & dir, "--bogus=1"], noteCompletion) == 2
    check runProducer(["--program=tool", "--program=again",
      "--binary=" & binary, "--out-dir=" & dir], noteCompletion) == 2
    check runProducer(["--program", "--binary=" & binary,
      "--out-dir=" & dir], noteCompletion) == 2
    check runProducer(["--program=a/b", "--binary=" & binary,
      "--out-dir=" & dir / "c"], noteCompletion) == 1
    check not dirExists(dir / "c")
    # A binary that cannot be read is not a binary without a note: refused.
    check runProducer(["--program=tool", "--binary=" & dir / "absent",
      "--out-dir=" & dir / "d"], noteCompletion) == 1
    check not dirExists(dir / "d")
    check not validCompletionProgram("")
    check not validCompletionProgram("..")
    check not validCompletionProgram("a\\b")
    check validCompletionProgram("csm14-describe")

suite "t_completion_files: program names and required arguments":

  test "`.` and a name holding NUL are not program names":
    check not validCompletionProgram(".")
    check not validCompletionProgram("tool\0x")

  test "an empty --program is a usage error even when the rest is given":
    let dir = scratchDir()
    defer: removeDir(dir)
    check runProducer(["--program=", "--binary=" & dir / "x",
      "--out-dir=" & dir / "e"], noteCompletion) == 2
    check not dirExists(dir / "e")
