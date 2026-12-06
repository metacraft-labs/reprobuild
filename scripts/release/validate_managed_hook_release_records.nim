## validate_managed_hook_release_records RECORDS
##
## Applies the record rules of ``managed_hook_releases`` to the file RECORDS
## and exits non-zero, naming every violation, when it breaks one. Run by
## ``managed_hook_release_records.sh`` before it keeps an appended record, so
## a release that would break them is refused at the release step instead of
## at the first build that compiles the records in.

import std/[os, strutils]
import ../../libs/repro_cli_support/src/repro_cli_support/managed_hook_releases

when isMainModule:
  if paramCount() != 1:
    stderr.writeLine("usage: validate_managed_hook_release_records RECORDS")
    quit(2)
  let path = paramStr(1)
  let text =
    try: readFile(path)
    except IOError as err:
      stderr.writeLine("cannot read " & path & ": " & err.msg)
      quit(1)
  let parsed = parseReleaseContractRecords(text)
  let problems = parsed.errors & releaseContractRecordViolations(parsed.records)
  if problems.len > 0:
    for problem in problems:
      stderr.writeLine(path & ": " & problem)
    quit(1)
  echo path & ": " & $parsed.records.len & " record line(s) satisfy the rules"
