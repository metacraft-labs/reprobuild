## The shell completion files of a program described in its ``repro.nim``.
##
## An ``executable`` with a ``cli:`` section describes a program's command
## line. When a package builds such an executable with ``nim c``, the
## provider gives it a completion edge (``runtime_provider``), which runs
## ``repro-completion-files`` after the compile. It writes the program's
## Bash, Zsh, Fish and PowerShell completion scripts from two facts:
##
## * **the program's name**, the one the ``<name>CliDescription`` template
##   passes to the program's CLI generator (the executable's ``name:``, else
##   the executable's name);
## * **the completion entry word**, the first argument through which a script
##   asks the program for candidates, taken from the built binary's
##   Executable Protocol Note:
##
##   * a note that lists ``complete-request/1`` (a program that registers
##     nim-entrypoints' ``describeProgram`` and whose build enables its
##     ``complete`` entry, or one whose main module names its clispec
##     description as its own command line with ``cliOwnCommandLine``)
##     gives ``--exec-protocol=complete-request/1``;
##   * a note that does not list it, and a binary that carries no note at
##     all, give **no files**. A program states that it answers completion
##     requests by listing ``complete-request/1`` in its note; any other
##     word a script could call (clispec's hidden ``__complete``, say) is
##     one the build cannot know the program answers, and a program that
##     does not answer it prints its failure into the user's shell on Tab.
##     The producer writes nothing, removes the program's files an earlier
##     build wrote, says why in one line, and succeeds.
##
## A packaging producer that installs the files makes them ordinary outputs
## of the edge (``runtime_provider``), so a package of a binary that gets no
## files fails at the edge, which names them; the producer's
## ``omitShellCompletion`` leaves them out of the package instead.
##
## The note is a short list of protocol ids the binary carries in its own
## file (https://github.com/metacraft-labs/nim-exec-protocols). The producer
## program (``apps/repro-completion-files``) reads it with nim-exec-protocols'
## reader and never runs the binary, which is what makes the files right for
## a binary the build host cannot run. Clispec's scripts hold no grammar:
## each is a function of the shell, the program's name and the entry word
## (``clispec/completion_scripts``), so for a binary whose build enables
## nim-entrypoints' ``complete`` and ``completion`` entries they are
## byte-identical to what it prints for
## ``--exec-protocol=completion-script/1 <shell>``.
##
## The files are named as reprobuild's own release names its scripts:
##
## ============= ====================
## shell         file
## ============= ====================
## bash          ``<program>.bash``
## zsh           ``_<program>``
## fish          ``<program>.fish``
## powershell    ``<program>.ps1``
## ============= ====================
##
## Imports the standard library and clispec only, so the provider, which
## names the producer's command line through this module, compiles nothing
## else; the producer program passes ``runProducer`` the note reader.

import std/[os, strutils]

import clispec/[completion, completion_scripts, parser]

const
  CompletionFilesProducerName* = "repro-completion-files"
    ## The program the completion edge runs, installed beside the engine.
  CompleteRequestProtocol* = "complete-request/1"
    ## The protocol of a completion request, as an Executable Protocol Note
    ## lists it (nim-exec-protocols' ``completeRequestProtocol``, spelled
    ## here so this module imports nothing beyond clispec).
  ProtocolCompletionEntry* = "--exec-protocol=" & CompleteRequestProtocol
    ## The entry word of a program whose note lists ``complete-request/1``.
  CompletionShells* = [cshBash, cshZsh, cshFish, cshPowerShell]
    ## The shells a completion edge writes files for, in this order.

proc validCompletionProgram*(program: string): bool =
  ## Whether ``program`` can name completion files: not empty, not ``.`` or
  ## ``..``, and without a path separator or a NUL.
  program.len > 0 and program notin [".", ".."] and
    not program.contains({'/', '\\', '\0'})

proc completionFileName*(shell: CliShell; program: string): string =
  ## The file name of ``shell``'s completion script for ``program``.
  case shell
  of cshBash: program & ".bash"
  of cshZsh: "_" & program
  of cshFish: program & ".fish"
  of cshPowerShell: program & ".ps1"

proc completionFileNames*(program: string): seq[string] =
  ## The file names of every shell's script for ``program``, in
  ## ``CompletionShells`` order.
  for shell in CompletionShells:
    result.add(completionFileName(shell, program))

type
  NoteCompletion* = enum
    ## What a built binary's Executable Protocol Note says about completion.
    ncListed     ## the note lists ``complete-request/1``
    ncUnlisted   ## the binary has a note, and it does not list it
    ncNoNote     ## the binary carries no note

proc completionEntryOf*(note: NoteCompletion): string =
  ## The completion entry word of a program whose note says ``note``, or ""
  ## when its files must not be written: only a note that lists
  ## ``complete-request/1`` names a word a script may call.
  case note
  of ncListed: ProtocolCompletionEntry
  of ncUnlisted, ncNoNote: ""

proc noFilesReason(note: NoteCompletion; binary: string): string =
  ## Why a binary whose note says ``note`` gets no completion files, for
  ## the producer's one line.
  case note
  of ncNoNote:
    binary & " carries no Executable Protocol Note, so it does not list " &
      CompleteRequestProtocol
  of ncUnlisted, ncListed:
    "the Executable Protocol Note of " & binary & " does not list " &
      CompleteRequestProtocol

proc completionScripts*(program, entry: string):
    seq[tuple[fileName, text: string]] =
  ## Every shell's completion script for ``program`` whose scripts ask for
  ## candidates through ``entry``, with its file name, in
  ## ``CompletionShells`` order. The text is clispec's, byte for byte.
  for shell in CompletionShells:
    result.add((completionFileName(shell, program),
      cliCompletionScript(shell, program,
        options = CliOptions(completionEntry: entry))))

proc producerArgv*(producer, program, binary, outDir: string):
    seq[string] =
  ## The completion edge's command line: ``producer`` writes ``program``'s
  ## files into ``outDir``, taking the entry word from the note of the
  ## built ``binary``.
  @[producer, "--program=" & program, "--binary=" & binary,
    "--out-dir=" & outDir]

const ProducerUsage* = CompletionFilesProducerName &
  " --program=<name> --binary=<built binary> --out-dir=<dir>"

proc writeCompletionFiles*(program, entry, outDir: string) =
  ## Writes ``program``'s completion files, asking for candidates through
  ## ``entry``, into ``outDir`` (created when missing). Raises
  ## ``ValueError`` for an invalid program name, ``IOError``/``OSError``
  ## when a file cannot be written.
  if not validCompletionProgram(program):
    raise newException(ValueError, "cannot name completion files after `" &
      program & "`: a program name is not empty and has no path separator")
  createDir(outDir)
  for (fileName, text) in completionScripts(program, entry):
    writeFile(outDir / fileName, text)

proc runProducer*(args: openArray[string];
                  noteCompletion: proc (binary: string): NoteCompletion):
    int =
  ## The program ``repro-completion-files``: parses ``args``
  ## (``--program=``, ``--binary=``, ``--out-dir=``, each once), asks
  ## ``noteCompletion`` what the binary's note says about
  ## ``complete-request/1`` (it raises ``IOError``/``OSError`` when the
  ## binary cannot be read) and writes the files, or none when the binary
  ## has no note or its note does not list it (see the module's header).
  ## Returns the exit code: 0 on success, including when it wrote no files;
  ## 2 for a usage error; 1 when the binary cannot be read or the files
  ## cannot be written.
  var program, binary, outDir: string
  var seen: seq[string]
  for arg in args:
    let eq = arg.find('=')
    let key = if eq > 0: arg[0 ..< eq] else: arg
    if key notin ["--program", "--binary", "--out-dir"] or eq < 0:
      stderr.writeLine(CompletionFilesProducerName & ": unknown argument `" &
        arg & "`; usage: " & ProducerUsage)
      return 2
    if key in seen:
      stderr.writeLine(CompletionFilesProducerName & ": " & key &
        " given twice; usage: " & ProducerUsage)
      return 2
    seen.add(key)
    let value = arg[eq + 1 .. ^1]
    case key
    of "--program": program = value
    of "--binary": binary = value
    else: outDir = value
  if program.len == 0 or binary.len == 0 or outDir.len == 0:
    stderr.writeLine(CompletionFilesProducerName &
      ": --program, --binary and --out-dir are required; usage: " &
      ProducerUsage)
    return 2
  try:
    if not validCompletionProgram(program):
      raise newException(ValueError, "cannot name completion files after `" &
        program & "`: a program name is not empty and has no path separator")
    let note = noteCompletion(binary)
    let entry = completionEntryOf(note)
    if entry.len == 0:
      # Files an earlier build wrote would still call the old word; the
      # engine removes them before the edge runs, and so does this, for a
      # run outside the engine.
      for name in completionFileNames(program):
        removeFile(outDir / name)
      stdout.writeLine(CompletionFilesProducerName & ": wrote no " &
        "completion files for " & program & ": " &
        noFilesReason(note, binary) & ", and a script may call no other " &
        "word (a program that registers nim-entrypoints' describeProgram " &
        "lists it when its build enables the complete entry, and one " &
        "whose main module names its clispec command line with " &
        "cliOwnCommandLine lists it too)")
      return 0
    writeCompletionFiles(program, entry, outDir)
    stdout.writeLine(CompletionFilesProducerName & ": wrote " &
      $CompletionShells.len & " completion files for " & program &
      " (entry word " & entry & ")")
    0
  except CatchableError as err:
    stderr.writeLine(CompletionFilesProducerName & ": " & err.msg)
    1
