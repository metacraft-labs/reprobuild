## The thin client's answer to a confirmed ``repro dev-env export`` no-op
## (see ``apps/repro-client/repro_client.nim``). Its flags are read from
## repro's command-line description (``repro_cli_support/cli_description``)
## at compile time, so this reader and the engine's parser agree on every
## spelling; anything it does not recognise is handed to the engine.

import std/[os, strutils]

import repro_dev_env_engine/[cache_key, directory_trust]

import ./cli_description

const
  CanonicalProjectFileName = "repro.nim"
  LegacyProjectFileName = "reprobuild.nim"

type
  DevEnvFastPathResult* = object
    handled*: bool
    exitCode*: int

  ParsedFastExport = object
    shell: string
    projectRoot: string
    activity: string
    developOverridesPath: string
    allowStale: bool

const
  ExportCommand = @["dev-env", "export"]
  ProjectRootFlag = reproFlagSpellings(ExportCommand, "projectRoot")
  ActivityFlag = reproFlagSpellings(ExportCommand, "activity")
  DevelopOverridesFlag = reproFlagSpellings(ExportCommand, "developOverrides")
  PreActivationEnvFlag = reproFlagSpellings(ExportCommand, "preActivationEnv")
  AllowStaleFlag = reproFlagSpellings(ExportCommand, "allowStale")

proc takeValue(args: openArray[string]; i: var int;
               spellings: openArray[string]; value: var string): bool =
  ## Whether ``args[i]`` is one of a value flag's ``spellings``, as
  ## ``--flag=value`` or ``--flag value``; its value goes to ``value`` and
  ## ``i`` moves past it. A flag with no value left raises.
  for spelling in spellings:
    if args[i].startsWith(spelling & "="):
      value = args[i][spelling.len + 1 .. ^1]
      return true
    if args[i] == spelling:
      if i + 1 >= args.len:
        raise newException(ValueError, spelling & " requires a value")
      inc i
      value = args[i]
      return true
  false

proc parseFastExportArgs(args: openArray[string]): ParsedFastExport =
  ## The command line of ``dev-env export`` as the engine reads it; anything
  ## else (an unknown flag, a second positional, ``--``, ``--help``) raises,
  ## and the invocation goes to the engine.
  var i = 0
  var preActivationEnv = ""
  while i < args.len:
    let arg = args[i]
    if takeValue(args, i, ProjectRootFlag, result.projectRoot) or
        takeValue(args, i, ActivityFlag, result.activity) or
        takeValue(args, i, DevelopOverridesFlag,
          result.developOverridesPath) or
        takeValue(args, i, PreActivationEnvFlag, preActivationEnv):
      discard
    elif arg in AllowStaleFlag:
      result.allowStale = true
    elif arg.startsWith("-") or result.shell.len > 0:
      raise newException(ValueError, "delegate to full CLI")
    else:
      result.shell = arg
    inc i
  if result.shell.len == 0:
    raise newException(ValueError, "missing shell")
  if result.activity.len == 0:
    result.activity = "default"

proc fastNoOpScript(shell: string): string =
  case shell.normalize()
  of "bash", "zsh":
    ": # repro shell hook: no-op (cache key unchanged)\n"
  of "fish", "nushell", "nu", "pwsh", "powershell", "ps", "ps1":
    "# repro shell hook: no-op (cache key unchanged)\n"
  else:
    ""


proc findDevEnvProjectRoot(startPath: string): string =
  ## The nearest directory at or above ``startPath`` that holds a project
  ## file; "" when there is none, or when one holds both spellings.
  var cursor = os.normalizedPath(absolutePath(startPath))
  if fileExists(cursor) and not dirExists(cursor):
    cursor = parentDir(cursor)
  while cursor.len > 0:
    let canonical = cursor / CanonicalProjectFileName
    let legacy = cursor / LegacyProjectFileName
    let hasCanonical = fileExists(canonical)
    let hasLegacy = fileExists(legacy)
    if hasCanonical and hasLegacy:
      return ""
    if hasCanonical or hasLegacy:
      return cursor
    let parent = parentDir(cursor)
    if parent == cursor or parent.len == 0:
      break
    cursor = parent
  ""

proc unaskedCommandProject*(args: openArray[string]; cwd: string):
    tuple[unasked, readsRecipe: bool; projectRoot: string] =
  ## Whether ``args`` is a command that shell start-up files, hooks and
  ## prompts run, whether it reads the project's recipe (of these only
  ## ``dev-env export`` does), and the project it concerns: the one
  ## ``dev-env export`` names, else the one around ``cwd``.
  ## ``projectRoot`` is "" where there is no project.
  if args.len == 0:
    return
  let second = if args.len > 1: args[1] else: ""
  case args[0]
  of "prompt", "completion":
    result.unasked = true
  of "shell":
    result.unasked = second == "hook"
  of "dev-env":
    result.unasked = second in ["export", "deactivate"]
  else:
    discard
  if not result.unasked:
    return
  if second == "export" and args[0] == "dev-env":
    result.readsRecipe = true
    try:
      let named = parseFastExportArgs(args.toOpenArray(2, args.high)).
        projectRoot
      if named.len > 0:
        result.projectRoot = os.normalizedPath(absolutePath(named, cwd))
        return
    except CatchableError:
      # A command line the command itself will refuse concerns no project.
      return
  if cwd.len > 0:
    result.projectRoot = findDevEnvProjectRoot(cwd)

proc exportArgsFrom*(args: openArray[string]; cwd: string): seq[string] =
  ## The ``dev-env export`` command line ``args``, written so that it means
  ## the same in every working directory: a relative path given to a flag is
  ## resolved against ``cwd``, the directory it was written for.
  result = @args
  var i = 2
  while i < result.len:
    let at = i
    var value = ""
    if takeValue(result, i, ActivityFlag, value):
      discard  # Not a path, whatever it looks like.
    elif takeValue(result, i, ProjectRootFlag, value) or
        takeValue(result, i, DevelopOverridesFlag, value) or
        takeValue(result, i, PreActivationEnvFlag, value):
      if value.len > 0:
        let full = os.normalizedPath(absolutePath(value, cwd))
        result[i] =
          if i > at: full
          else: result[i][0 ..< result[i].len - value.len] & full
    inc i

proc tryDevEnvExportFastPath*(args: openArray[string]): DevEnvFastPathResult =
  ## Handle only a confirmed ``dev-env export`` no-op. Usage errors, stale
  ## requests, misses, and full activations deliberately fall through to the
  ## complete CLI so diagnostics and behavior remain centralized there.
  if args.len < 2 or args[0] != "dev-env" or args[1] != "export":
    return
  let exportArgs =
    if args.len > 2:
      args[2 .. ^1]
    else:
      @[]
  var parsed: ParsedFastExport
  try:
    parsed = parseFastExportArgs(exportArgs)
  except CatchableError:
    return
  if parsed.allowStale:
    return
  let script = fastNoOpScript(parsed.shell)
  if script.len == 0:
    return
  if parsed.projectRoot.len == 0:
    parsed.projectRoot = findDevEnvProjectRoot(getCurrentDir())
    if parsed.projectRoot.len == 0:
      return
  else:
    parsed.projectRoot = os.normalizedPath(absolutePath(parsed.projectRoot))
  let allowed =
    try: implicitActivationAllowed(parsed.projectRoot)
    except CatchableError: return  # The complete CLI reports it.
  if not allowed:
    proc samePath(a, b: string): bool =
      if a == b: return true
      if a.len == 0 or b.len == 0: return false
      var canonicalA = a
      var canonicalB = b
      try: canonicalA = expandFilename(a)
      except CatchableError: discard
      try: canonicalB = expandFilename(b)
      except CatchableError: discard
      return canonicalA == canonicalB

    if samePath(getEnv("__REPRO_WARNED"), parsed.projectRoot):
      return DevEnvFastPathResult(handled: true, exitCode: 0)
    return

  let activeKey = getEnv("__REPRO_APPLIED")
  if activeKey.len == 0:
    return
  # Compared against the ACTIVE activation's prompt watch manifest -- the
  # observed inputs it was built from -- located from
  # `$__REPRO_ACTIVE_MANIFEST` (spelled literally: this module stays off the
  # shell-export module's imports). The engine's own fast-path check in
  # `repro dev-env export` derives the same path through the same proc, and
  # the two must agree byte for byte. See the prompt watch section of
  # `repro_dev_env_engine/cache_key`.
  let watchManifest = promptWatchManifestPathFor(
    getEnv("__REPRO_ACTIVE_MANIFEST"))
  let candidateKey = computeDevEnvEdgeCacheKey(parsed.projectRoot,
    parsed.activity, "", parsed.developOverridesPath, watchManifest)
  if candidateKey != activeKey:
    return
  stdout.write(script)
  DevEnvFastPathResult(handled: true, exitCode: 0)
