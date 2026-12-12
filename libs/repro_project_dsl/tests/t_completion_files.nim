## The completion files ``repro-completion-files`` writes
## (``repro_project_dsl/completion_files``): their names, the entry word taken
## from the built binary's Executable Protocol Note, and the scripts
## themselves.
##
## * a binary whose note lists ``complete-request/1`` gives
##   ``--exec-protocol=complete-request/1``; one whose note lists other
##   protocols, or that carries no note, gives clispec's ``__complete``;
## * a binary that cannot be read fails instead of silently giving
##   ``__complete``;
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

proc listsCompleteRequest(binary: string): bool =
  ## What the producer program passes ``runProducer``.
  readExecProtocols(binary).answers(CompleteRequestProtocol)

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
    check completionEntryOf(true) == "--exec-protocol=complete-request/1"
    check completionEntryOf(false) == DefaultCompletionEntry
    check DefaultCompletionEntry == "__complete"
    let dir = scratchDir()
    defer: removeDir(dir)
    check listsCompleteRequest(fakeBinary(dir, "described", DescribedNote))
    check not listsCompleteRequest(fakeBinary(dir, "other", OtherNote))
    check not listsCompleteRequest(fakeBinary(dir, "none", ""))

  test "each script is clispec's, byte for byte":
    for entry in [ProtocolCompletionEntry, DefaultCompletionEntry]:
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
      "--out-dir=" & dir / "a"], listsCompleteRequest) == 0
    for (name, text) in completionScripts("tool", ProtocolCompletionEntry):
      check readFile(dir / "a" / name) == text
    # A note without the protocol, and no note at all: clispec's word.
    for (label, note) in [("b", OtherNote), ("c", "")]:
      let binary = fakeBinary(dir, "bin-" & label, note)
      check runProducer(["--program=tool", "--binary=" & binary,
        "--out-dir=" & dir / label], listsCompleteRequest) == 0
      for (name, text) in completionScripts("tool", DefaultCompletionEntry):
        check readFile(dir / label / name) == text

  test "usage errors exit 2; a bad name or binary exits 1 and writes nothing":
    let dir = scratchDir()
    defer: removeDir(dir)
    let binary = fakeBinary(dir, "described", DescribedNote)
    check runProducer([], listsCompleteRequest) == 2
    check runProducer(["--program=tool"], listsCompleteRequest) == 2
    check runProducer(["--program=tool", "--out-dir=" & dir],
      listsCompleteRequest) == 2
    check runProducer(["--program=tool", "--binary=" & binary,
      "--out-dir=" & dir, "--bogus=1"], listsCompleteRequest) == 2
    check runProducer(["--program=tool", "--program=again",
      "--binary=" & binary, "--out-dir=" & dir], listsCompleteRequest) == 2
    check runProducer(["--program", "--binary=" & binary,
      "--out-dir=" & dir], listsCompleteRequest) == 2
    check runProducer(["--program=a/b", "--binary=" & binary,
      "--out-dir=" & dir / "c"], listsCompleteRequest) == 1
    check not dirExists(dir / "c")
    # A binary that cannot be read is no note: refused, not `__complete`.
    check runProducer(["--program=tool", "--binary=" & dir / "absent",
      "--out-dir=" & dir / "d"], listsCompleteRequest) == 1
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
      "--out-dir=" & dir / "e"], listsCompleteRequest) == 2
    check not dirExists(dir / "e")
