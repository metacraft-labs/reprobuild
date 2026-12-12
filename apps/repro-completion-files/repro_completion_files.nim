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
## (https://github.com/metacraft-labs/nim-exec-protocols). The rest is
## ``repro_project_dsl/completion_files``'s ``runProducer``; see that module
## for the files and the word.

import std/os

import exec_protocols/reader

import repro_project_dsl/completion_files

proc listsCompleteRequest(binary: string): bool =
  ## Whether ``binary``'s note lists ``complete-request/1``. A file without
  ## a note lists nothing; one that cannot be read raises.
  readExecProtocols(binary).answers(CompleteRequestProtocol)

when isMainModule:
  quit runProducer(commandLineParams(), listsCompleteRequest)
