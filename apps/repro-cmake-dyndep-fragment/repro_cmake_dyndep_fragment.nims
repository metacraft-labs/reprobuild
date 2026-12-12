# This program imports reprobuild's root `repro.nim` in the project DSL's thin
# mode (see the program's header). Reprobuild's `config.nims` defines
# `reproEvalMode` for every compile in the tree, which would compile the
# engine with it; Nim reads this file after that one, and only when this
# program is the main module, so every compile of it (`just build`, the
# `apps` graph edge, `nim check`) is thin.
switch("undef", "reproEvalMode")

# Its entries: ``main`` and the self-description entries ``describeProgram``
# registers, which nim-entrypoints compiles in only when the build names
# them (it builds ``main`` alone by default). They are what make the
# binary's Executable Protocol Note list ``complete-request/1``, so the
# completion files a package build writes for it ask the program for
# candidates through ``--exec-protocol=complete-request/1``.
switch("define", "entrypoint=main,complete,completion,help-json,config-schema")
