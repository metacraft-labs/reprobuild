## `repro-rustc-launcher`: the process of a compile edge fed by a build-script
## run.
##
## It completes the edge's rustc command line and environment from the run
## edges' interpreted output, runs rustc, waits for it, and records the argv
## it executed and the `env-dep` names rustc reported; see
## `libs/repro_cargo_edge/src/repro_cargo_edge/launcher.nim`.
##
## Its own binary, a sibling of `repro-rustc-wrapper`, because it is a
## declared, content-checked input of every edge it runs. Its image is part
## of those edges' keys, so it links the directive-record codec and the
## plan's types (`cargo_plan`, `record_mode`), but not the engine. A change
## to any of those modules changes the image and re-keys every fed unit.
import std/os
import repro_cargo_edge/launcher

proc cExit(status: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}

when isMainModule:
  # The C `exit` keeps the low eight bits of a status above 127; Nim's `quit`
  # narrows it to a signed byte.
  let code = runLauncherCommand(commandLineParams())
  stdout.flushFile()
  stderr.flushFile()
  cExit(cint(code))
