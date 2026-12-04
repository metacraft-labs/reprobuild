## The launcher: the process of a compile edge fed by a build-script run.
##
## A unit of cargo's plan is FED when part of its command line or environment
## comes from a build script's output (`cargo_plan.isFed`): its argv holds
## SLOTS (`${slot:<kind>:<run>[:<bin>]}`, one per sentinel group cargo
## placed), a path list in its environment may hold one as an entry, it may
## take `rustc-env` variables from its package's run, and it receives that
## run's `OUT_DIR`. The plan is emitted before any build script has run, so
## the edge's argv keeps the slots, and this program completes them when the
## edge runs, from the run edges' normalised directive records
## (`directive_record`), which the edge declares as inputs:
##
##   repro-rustc-launcher --record FILE --dep-info FILE
##       [--feeder RUN DIRECTIVES OUT_DIR]... [--env-slot RUN]...
##       [--root LABEL=PATH]... -- RUSTC [ARGS...]
##
## WHAT IT DOES, in order:
##
## 1. EXPANDS each value it reads: `${OUT_DIR}` as the `OUT_DIR` of the run
##    that wrote the record (the feeder's `OUT_DIR`), every other root token
##    as the root given with `--root`, and `$$` as `$`
##    (`record_mode.expandRecorded`). A token naming a root it was not given
##    fails the launch.
## 2. FILLS THE SLOTS, each with its kind's values in the order the script
##    printed them, as the flags cargo emits for that kind
##    (https://doc.rust-lang.org/cargo/reference/build-scripts.html#outputs-of-the-build-script):
##    `--cfg V`, `--check-cfg V`, `-l V`, `-L V` (both link-search kinds),
##    `-C link-arg=V` (every `rustc-link-arg*` kind; for
##    `rustc-link-arg-bin` only the values `BIN=ARG` naming the slot's
##    binary, as `-C link-arg=ARG`). An empty kind leaves nothing behind. In
##    a path list a slot entry becomes the paths of its values (without a
##    `KIND=` prefix), and only a link-search kind may stand there. Every
##    other argument and entry is passed as it is.
##
##    The two link-search kinds are two slots, the paths inside the run's
##    `OUT_DIR` and those outside it, each filled in printed order. That is
##    cargo's own order: measured with cargo 1.94.0, a script printing
##    inside, outside, inside, outside, then `rustc-flags=-L outside -L
##    inside` gets every inside path first, in printed order (a repeat
##    kept), then every outside path in printed order, so the order across
##    the two kinds never reaches rustc (`test_rqe_cg5_plan_completes_to_cargos_argv`).
## 3. SETS THE ENVIRONMENT: the `rustc-env` values of each `--env-slot` run,
##    `VAR=VALUE` in printed order (a later one wins, as cargo sets them one
##    after the other), over the edge's own environment, and every path list
##    completed as above.
## 4. RUNS RUSTC AND WAITS FOR IT, rather than replacing itself with it, and
##    ends with its status (128 + the signal when it was killed).
## 5. After a successful compile, WRITES THE LAUNCH RECORD (`--record`, a
##    declared output of the edge, kept in its cache record and restored with
##    it): the argv it executed and the variables it set, normalised against
##    the roots (`record_mode.logicalize`) so the record names no path of
##    this checkout, and the names of the variables rustc lists as
##    `# env-dep:` lines in the unit's dep-info file (`--dep-info`), which is
##    every variable an `env!` or `option_env!` of the crate read. The edge's
##    own argv is its KEYED argv; the record holds the EXECUTED one. The
##    names are what a later check compares with the development
##    environment on every build of the edge, on a cache hit as on a miss,
##    because a hit runs no launcher.
##
## The launcher is its own executable, a sibling of the rustc wrapper, and a
## declared, content-checked input of every edge it runs: unlike the wrapper,
## which never changes a command line, it computes the argv rustc gets, so its
## code is part of the unit's key. Keeping it out of the wrapper's image keeps
## that key off the wrapper's measurement code.
##
## POSIX only: a fed unit is not built on Windows, where the record run that
## plans it is refused.

import std/[algorithm, os, sets, strutils]
when defined(posix):
  import std/posix

import ssz_serialization
import repro_core/codec

import ./[cargo_plan, directive_record, record_mode]

const
  LauncherName* = "repro-rustc-launcher"
  LauncherUsage* = "usage: " & LauncherName & " --record FILE " &
    "--dep-info FILE [--feeder RUN DIRECTIVES OUT_DIR]... " &
    "[--env-slot RUN]... [--root LABEL=PATH]... -- RUSTC [ARGS...]\n"
  LaunchRecordMagic* = "reprobuild.cargoLaunch.v1"
  LaunchRecordSchemaVersion* = 1'u16
  LaunchRecordFileName* = "reprobuild-launch.rbsz"
    ## The launch record's name in the unit's output directory.
  EnvDepPrefix = "# env-dep:"
    ## rustc's dep-info line for an environment variable the crate read
    ## through `env!` or `option_env!`: `# env-dep:NAME=VALUE` for a set
    ## variable, `# env-dep:NAME` for an unset one (checked against the
    ## suite's rustc by `t_launcher`; the format is not a documented
    ## interface). Only the name is read.
  LinkSearchSlotKinds* = ["rustc-link-search-in-out-dir",
    "rustc-link-search-outside-out-dir"]
  LinkSearchPathKinds = ["dependency", "crate", "native", "framework", "all"]

type
  LauncherError* = object of CatchableError

  LaunchFeeder* = object
    ## A build-script run the unit takes values from.
    run*: string         ## its plan id, as the slots name it
    directives*: string  ## its directives directory (absolute)
    outDir*: string      ## its `OUT_DIR` (absolute)

  LaunchOptions* = object
    record*: string
    depInfo*: string
    feeders*: seq[LaunchFeeder]
    envSlots*: seq[string]
    roots*: seq[string]       ## `LABEL=PATH`
    command*: seq[string]     ## rustc and its arguments, slots in place

  Launch* = object
    ## A completed command line and what the launcher sets.
    argv*: seq[string]
    env*: seq[(string, string)]
      ## the variables set or changed, in the order they were set

  LaunchRecord* = object
    argv*: seq[string]     ## the executed argv, normalised
    env*: seq[string]      ## `NAME=value`, normalised, sorted by name
    envDeps*: seq[string]  ## sorted, unique

proc launchFail(msg: string) {.noreturn.} =
  raise newException(LauncherError, msg)

# ---------------------------------------------------------------------------
# The arguments.

proc parseLaunchArgs*(args: openArray[string]): LaunchOptions =
  ## The launcher's options. Raises `LauncherError`.
  var i = 0
  template value(i: var int; flag: string): string =
    if i + 1 >= args.len: launchFail(flag & " needs a value")
    inc i
    args[i]
  while i < args.len:
    let a = args[i]
    case a
    of "--record": result.record = value(i, a)
    of "--dep-info": result.depInfo = value(i, a)
    of "--env-slot": result.envSlots.add value(i, a)
    of "--root": result.roots.add value(i, a)
    of "--feeder":
      if i + 3 >= args.len: launchFail("--feeder needs RUN DIRECTIVES OUT_DIR")
      result.feeders.add LaunchFeeder(run: args[i + 1],
        directives: args[i + 2], outDir: args[i + 3])
      i += 3
    of "--":
      result.command = args[i + 1 .. ^1]
      break
    else: launchFail("unknown argument " & a.escape())
    inc i
  if result.record.len == 0: launchFail("--record is required")
  if result.depInfo.len == 0:
    # Without it the env-dep names could not be recorded, and a crate's
    # `env!` of a variable cargo does not set would go unseen.
    launchFail("--dep-info is required")
  for (flag, path) in [("--record", result.record),
                       ("--dep-info", result.depInfo)]:
    if not path.isAbsolute:
      launchFail(flag & " must be absolute: " & path)
  var runs = initHashSet[string]()
  for f in result.feeders:
    if f.run.len == 0 or not f.directives.isAbsolute or
        not f.outDir.isAbsolute:
      launchFail("--feeder needs a run and two absolute directories: " &
        f.run & " " & f.directives & " " & f.outDir)
    if f.run in runs: launchFail("the run " & f.run & " is given twice")
    runs.incl f.run
  for r in result.envSlots:
    if r notin runs:
      launchFail("--env-slot names " & r & ", which is no --feeder")
  if result.command.len == 0: launchFail("no rustc command after --")
  if not result.command[0].isAbsolute:
    launchFail("rustc must be named by an absolute path: " &
      result.command[0])

proc launcherArgv*(launcher, record, depInfo: string;
                   feeders: openArray[LaunchFeeder];
                   envSlots: openArray[string];
                   roots: openArray[RecordRoot];
                   command: openArray[string]): seq[string] =
  ## The argv of an edge whose process is the launcher (the inverse of
  ## `parseLaunchArgs`), with ``roots`` (their given spellings only).
  result = @[launcher, "--record", record, "--dep-info", depInfo]
  for f in feeders: result.add ["--feeder", f.run, f.directives, f.outDir]
  for r in envSlots: result.add ["--env-slot", r]
  for root in roots:
    if not root.resolved: result.add ["--root", root.label & "=" & root.path]
  result.add "--"
  result.add command

# ---------------------------------------------------------------------------
# Completing the command line and the environment.

proc parseRoots(roots: openArray[string]): seq[RecordRoot] =
  var text = ""
  for r in roots:
    if r.startsWith(OutDirRootLabel & "="):
      launchFail("the root label " & OutDirRootLabel & " is the feeding " &
        "run's own")
    text.add r & "\n"
  try:
    parseRecordRoots(text)
  except RecordModeError as err:
    launchFail(err.msg)

proc feederOf(opts: LaunchOptions; run: string): LaunchFeeder =
  for f in opts.feeders:
    if f.run == run: return f
  launchFail("a slot names the run " & run & ", which is no --feeder")

proc slotValues*(feeder: LaunchFeeder; kind: string;
                 roots: openArray[RecordRoot]): seq[string] =
  ## The values of ``kind`` that ``feeder``'s run wrote, in printed order,
  ## expanded on this host: `${OUT_DIR}` as the feeder's `OUT_DIR`, every
  ## other token as its root. Raises `LauncherError` for a record that is
  ## missing, malformed, or another run's or kind's.
  let path = feeder.directives / directiveFileName(kind)
  var rec: DirectiveRecord
  try:
    rec = readDirectiveRecord(path)
  except DirectiveRecordError, IOError:
    launchFail("cannot read the " & kind & " record of " & feeder.run &
      " (" & path & "): " & getCurrentExceptionMsg())
  if rec.run != feeder.run or rec.kind != kind:
    launchFail(path & " holds the " & rec.kind & " values of " & rec.run &
      ", not the " & kind & " values of " & feeder.run)
  let all = @[RecordRoot(label: OutDirRootLabel, path: feeder.outDir)] &
    @roots
  for v in rec.values:
    try:
      result.add expandRecorded(all, v)
    except RecordModeError as err:
      launchFail("a " & kind & " value of " & feeder.run & " cannot be " &
        "expanded: " & err.msg)

proc searchPathOf(value: string): string =
  ## A `rustc-link-search` value's path, without its `KIND=`.
  let eq = value.find('=')
  if eq > 0 and value[0 ..< eq] in LinkSearchPathKinds: value[eq + 1 .. ^1]
  else: value

proc slotArguments*(slot: PlanSlot; values: openArray[string]): seq[string] =
  ## The arguments cargo emits for ``values`` of ``slot``'s kind, in order.
  for v in values:
    case slot.kind
    of "rustc-cfg": result.add ["--cfg", v]
    of "rustc-check-cfg": result.add ["--check-cfg", v]
    of "rustc-link-lib": result.add ["-l", v]
    of "rustc-link-search-in-out-dir", "rustc-link-search-outside-out-dir":
      result.add ["-L", v]
    of "rustc-link-arg-bin":
      let eq = v.find('=')
      if eq <= 0: launchFail("a rustc-link-arg-bin value without BIN=: " & v)
      if v[0 ..< eq] == slot.bin:
        result.add ["-C", "link-arg=" & v[eq + 1 .. ^1]]
    of "rustc-link-arg", "rustc-link-arg-bins", "rustc-link-arg-tests",
       "rustc-link-arg-examples", "rustc-link-arg-benches",
       "rustc-link-arg-cdylib":
      result.add ["-C", "link-arg=" & v]
    else:
      launchFail("a slot of kind " & slot.kind & " has no place in a " &
        "command line")

proc parseSlot(text: string): PlanSlot =
  try:
    parseSlotToken(text)
  except CargoPlanError as err:
    launchFail(err.msg)

proc completeLaunch*(opts: LaunchOptions;
                     env: openArray[(string, string)]): Launch =
  ## The command line and the variables ``opts`` complete, against the
  ## edge's environment ``env`` (see the module docstring, steps 1 to 3).
  ## Reads the feeders' records; runs nothing. Raises `LauncherError`.
  let roots = parseRoots(opts.roots)
  for a in opts.command:
    if not isSlotToken(a):
      result.argv.add a
      continue
    let slot = parseSlot(a)
    if slot.kind == "rustc-env":
      launchFail("a rustc-env slot in the command line: " & a)
    result.argv.add slotArguments(slot,
      slotValues(feederOf(opts, slot.run), slot.kind, roots))
  for (name, value) in env:
    if SlotTokenPrefix notin value: continue
    var parts: seq[string]
    for entry in splitPathList(value):
      if not isSlotToken(entry):
        parts.add entry
        continue
      let slot = parseSlot(entry)
      if slot.kind notin LinkSearchSlotKinds:
        launchFail("the variable " & name & " holds a " & slot.kind &
          " slot; only a link-search path can be an entry of a path list")
      for v in slotValues(feederOf(opts, slot.run), slot.kind, roots):
        parts.add searchPathOf(v)
    result.env.add (name, parts.join(":"))
  for run in opts.envSlots:
    for v in slotValues(feederOf(opts, run), "rustc-env", roots):
      let eq = v.find('=')
      if eq <= 0: launchFail("a rustc-env value without VAR=: " & v)
      result.env.add (v[0 ..< eq], v[eq + 1 .. ^1])

proc envDepNames*(depInfo: string): seq[string] =
  ## The names of the `# env-dep:` lines of a dep-info file's text, sorted
  ## and without repeats.
  var names = initHashSet[string]()
  for line in depInfo.splitLines:
    if not line.startsWith(EnvDepPrefix): continue
    let rest = line[EnvDepPrefix.len .. ^1]
    let eq = rest.find('=')
    let name = if eq >= 0: rest[0 ..< eq] else: rest
    if name.len > 0: names.incl name
  for n in names: result.add n
  result.sort()

# ---------------------------------------------------------------------------
# The record.

type
  LaunchTextList = List[SszText, MaxRecordValues]
  LaunchRecordSsz = object
    argv, env, envDeps: LaunchTextList

proc toList(items: openArray[string]): LaunchTextList =
  if items.len > MaxRecordValues:
    recordFail("a launch record holds more than " & $MaxRecordValues &
      " entries in one list")
  var texts: seq[SszText]
  for s in items: texts.add toText(s)
  LaunchTextList.init(texts)

proc fromList(list: LaunchTextList): seq[string] =
  for t in list.asSeq(): result.add fromBytes(t.asSeq())

proc encodeLaunchRecord*(r: LaunchRecord): seq[byte] =
  let wire = LaunchRecordSsz(argv: toList(r.argv), env: toList(r.env),
    envDeps: toList(r.envDeps))
  var payload: seq[byte]
  try:
    payload = SSZ.encode(wire)
  except SszError, IOError:
    recordFail("could not encode a launch record: " & getCurrentExceptionMsg())
  result.writeString(LaunchRecordMagic)
  result.writeU16Le(LaunchRecordSchemaVersion)
  result.writeU32Le(uint32(payload.len))
  result.add payload

proc decodeLaunchRecord*(bytes: openArray[byte]): LaunchRecord =
  ## The inverse of `encodeLaunchRecord`. Raises `DirectiveRecordError`.
  var pos = 0
  var version: uint16
  var length: uint32
  try:
    let magic = readString(bytes, pos)
    if magic != LaunchRecordMagic:
      recordFail("not a launch record: magic " & magic.escape())
    version = readU16Le(bytes, pos)
    length = readU32Le(bytes, pos)
  except EnvelopeError as err:
    recordFail("a truncated launch record: " & err.msg)
  if version != LaunchRecordSchemaVersion:
    recordFail("unsupported launch record version " & $version)
  if uint64(pos) + uint64(length) != uint64(bytes.len):
    recordFail("a launch record whose length does not match")
  var wire: LaunchRecordSsz
  try:
    wire = SSZ.decode(bytes.toOpenArray(pos, bytes.high), LaunchRecordSsz)
  except SszError, IOError:
    recordFail("an invalid launch record: " & getCurrentExceptionMsg())
  LaunchRecord(argv: fromList(wire.argv), env: fromList(wire.env),
    envDeps: fromList(wire.envDeps))

proc readLaunchRecord*(path: string): LaunchRecord =
  decodeLaunchRecord(toBytes(readFile(path)))

proc launchRecordOf*(launch: Launch; roots: openArray[string];
                     depInfoText: string): LaunchRecord =
  ## The record of a completed launch: its argv and variables normalised
  ## against ``roots`` (each under its given and its resolved spelling), and
  ## the `env-dep` names of ``depInfoText``.
  let rs = withResolvedSpellings(parseRoots(roots))
  for a in launch.argv: result.argv.add logicalize(rs, a)
  var env = launch.env
  # The last value set wins, as in the process's environment.
  var seen = initHashSet[string]()
  for i in countdown(env.high, 0):
    if env[i][0] in seen: continue
    seen.incl env[i][0]
    result.env.add env[i][0] & "=" & logicalize(rs, env[i][1])
  result.env.sort()
  result.envDeps = envDepNames(depInfoText)

# ---------------------------------------------------------------------------
# The process.

when defined(posix):
  proc spawnAndWait(argv: openArray[string];
                    env: openArray[string]): int =
    ## Run ``argv`` (argv[0] a path) with exactly ``env`` and this process's
    ## standard streams, and wait for it: its exit status, or 128 + the
    ## signal that killed it.
    let cargv = allocCStringArray(argv)
    defer: deallocCStringArray(cargv)
    let cenv = allocCStringArray(env)
    defer: deallocCStringArray(cenv)
    var actions: Tposix_spawn_file_actions
    if posix_spawn_file_actions_init(actions) != 0:
      launchFail("posix_spawn_file_actions_init failed")
    defer: discard posix_spawn_file_actions_destroy(actions)
    var attr: Tposix_spawnattr
    if posix_spawnattr_init(attr) != 0:
      launchFail("posix_spawnattr_init failed")
    defer: discard posix_spawnattr_destroy(attr)
    var pid: Pid
    let rc = posix_spawn(pid, argv[0].cstring, actions, attr, cargv, cenv)
    if rc != 0:
      launchFail("cannot start " & argv[0] & ": " & $strerror(rc))
    var status: cint
    while waitpid(pid, status, 0) < 0:
      if errno != EINTR: launchFail("waitpid failed for " & argv[0])
    if WIFEXITED(status): int(WEXITSTATUS(status))
    elif WIFSIGNALED(status): 128 + int(WTERMSIG(status))
    else: 1

proc runLaunch*(opts: LaunchOptions): int =
  ## Complete, run rustc, wait, and write the launch record after a
  ## successful compile (see the module docstring). Returns rustc's status.
  when not defined(posix):
    launchFail("the launcher is supported on POSIX hosts only")
  else:
    var env: seq[(string, string)]
    for name, value in envPairs(): env.add (name, value)
    let launch = completeLaunch(opts, env)
    var merged: seq[(string, string)] = env
    for (name, value) in launch.env:
      var found = false
      for pair in merged.mitems:
        if pair[0] == name:
          pair[1] = value
          found = true
      if not found: merged.add (name, value)
    var envp: seq[string]
    for (name, value) in merged: envp.add name & "=" & value
    let code = spawnAndWait(launch.argv, envp)
    if code != 0: return code
    var depText = ""
    try:
      depText = readFile(opts.depInfo)
    except IOError:
      launchFail("rustc succeeded but wrote no dep-info file at " &
        opts.depInfo & ", so its env-dep names cannot be recorded")
    writeRecordBytes(opts.record,
      encodeLaunchRecord(launchRecordOf(launch, opts.roots, depText)))
    0

proc runLauncherCommand*(args: openArray[string]): int =
  ## The executable's entry point. A failure of the launcher itself (a bad
  ## argument, a missing or malformed record, an unwritable output) is
  ## reported on standard error and exits 1, and writes no launch record.
  try:
    runLaunch(parseLaunchArgs(args))
  except LauncherError, DirectiveRecordError, IOError, OSError:
    stderr.writeLine LauncherName & ": " & getCurrentExceptionMsg()
    if getCurrentException() of LauncherError and
        "needs" in getCurrentExceptionMsg():
      stderr.write LauncherUsage
    1
