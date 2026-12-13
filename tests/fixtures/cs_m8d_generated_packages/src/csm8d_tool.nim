## `csm8d-tool`: parses the command line `repro.nim` declares with clispec's
## `cliProgram`, and names that description as its own command line
## (`cliOwnCommandLine`), so its Executable Protocol Note lists
## `complete-request/1`: a program the build writes completion files for.
## `--printCompletion=<shell>` prints the completion script clispec gives it
## for that note, the one asking through `--exec-protocol=complete-request/1`,
## which is what the packages must carry.
##
## When the test removes the `cli:` section, the description's template is
## not declared and the program prints a line and exits.

import std/os
import clispec
import clispec/program_note
import ../repro

when declared(csm8dToolCliDescription):
  csm8dToolCliDescription(cliProgram, Csm8dTool)

  cliOwnCommandLine(Csm8dTool)

  try:
    let conf = Csm8dTool.load(commandLineParams())
    if conf.printCompletion.len > 0:
      var shell: CliShell
      if not cliParseShell(conf.printCompletion, shell):
        quit 64
      stdout.write(Csm8dTool.completionScript(shell,
        options = CliOptions(completionEntry: CompleteRequestArgument)))
    else:
      echo "csm8d-tool"
  except CliHelpRequest as e:
    # Help, and the completion requests the scripts send.
    Csm8dTool.printHelp(e)
  except CliUsageError as e:
    Csm8dTool.printError(e)
    quit e.exitCode
else:
  echo "csm8d-tool has no description"
