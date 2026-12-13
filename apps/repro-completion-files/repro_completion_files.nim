## repro-completion-files: writes the shell completion files of a program
## described in its project's ``repro.nim``.
##
## The completion edge the provider gives an executable with a ``cli:``
## section runs it as
##
##   repro-completion-files --program=<name> --binary=<built binary>
##     --out-dir=<dir>
##
## It never runs the program: the scripts depend only on the program's name
## and on the completion entry word, which it takes from the built binary's
## Executable Protocol Note, read with nim-exec-protocols' reader
## (https://github.com/metacraft-labs/nim-exec-protocols). Only a binary
## whose note lists ``complete-request/1`` gets files; one whose note does
## not list it, or that carries no note, gets none. The rest is
## ``repro_project_dsl/completion_files``'s ``runProducer``; see that module
## for the files and the word.

import std/os

import exec_protocols/reader

import repro_project_dsl/completion_files

proc noteCompletion(binary: string): NoteCompletion =
  ## What ``binary``'s note says about ``complete-request/1``: listed, a
  ## note without it, or no note (no document found). A file that cannot be
  ## read raises.
  let note = readExecProtocols(binary)
  if note.answers(CompleteRequestProtocol): ncListed
  elif note.documents.len > 0: ncUnlisted
  else: ncNoNote

when isMainModule:
  quit runProducer(commandLineParams(), noteCompletion)
