import std/[os, osproc, sequtils, strtabs, strutils]

when defined(posix):
  import std/posix

import repro_core/powershell_quote
import repro_core/process_env
import repro_dev_env_artifacts
import repro_provider_runtime
import repro_platform

type
  DevEnvPrintFormat* = enum
    depPosix
    depFish
    depPowerShell
    depJson

proc parseDevEnvPrintFormat*(value: string): DevEnvPrintFormat =
  case value.normalize()
  of "posix", "sh", "bash", "zsh":
    depPosix
  of "fish":
    depFish
  of "powershell", "pwsh", "ps1":
    depPowerShell
  of "json":
    depJson
  else:
    raise newException(ValueError,
      "unsupported --print-env format: " & value)

proc validEnvName(name: string): bool =
  if name.len == 0:
    return false
  if not (name[0] in {'A'..'Z', 'a'..'z', '_'}):
    return false
  for ch in name:
    if not (ch in {'A'..'Z', 'a'..'z', '0'..'9', '_'}):
      return false
  true

proc requireEnvName(name: string) =
  if not validEnvName(name):
    raise newException(ValueError,
      "dev-env artifact contains invalid environment variable name: " & name)

proc posixQuote(value: string): string =
  result = "'"
  for ch in value:
    if ch == '\'':
      result.add("'\\''")
    else:
      result.add(ch)
  result.add("'")

proc fishQuote(value: string): string =
  result = "'"
  for ch in value:
    case ch
    of '\'':
      result.add("\\'")
    of '\\':
      result.add("\\\\")
    else:
      result.add(ch)
  result.add("'")

proc powerShellQuote(value: string): string =
  ## Every quote PowerShell reads as one doubled, the typographic ones
  ## included, and everything outside printable ASCII written as
  ## ``[char]0xHHHH``, so the hook reads the value back whatever the console
  ## code page is (``repro_core/powershell_quote``).
  powerShellAsciiString(value)

proc metadataOps(artifact: DevEnvArtifact; artifactPath = ""): seq[DevEnvShellOp] =
  if artifactPath.len > 0:
    result.add(DevEnvShellOp(kind: deskSetEnv,
      name: "REPRO_DEV_ENV_ARTIFACT",
      value: artifactPath))
  result.add(DevEnvShellOp(kind: deskSetEnv,
    name: "REPRO_DEV_ENV_PROJECT_ROOT",
    value: artifact.projectRoot))
  result.add(DevEnvShellOp(kind: deskSetEnv,
    name: "REPRO_DEV_ENV_SELECTED_ACTIVITIES",
    value: artifact.selectedActivities.join(",")))
  result.add(DevEnvShellOp(kind: deskSetEnv,
    name: "REPRO_DEV_ENV_TASKS",
    value: artifact.tasks.mapIt(it.name).join(",")))
  result.add(DevEnvShellOp(kind: deskSetEnv,
    name: "REPRO_DEV_ENV_SERVICES",
    value: artifact.services.mapIt(it.name).join(",")))

proc activationOps(artifact: DevEnvArtifact; artifactPath = "";
                   extraOps: openArray[DevEnvShellOp] = [];
                   preOps: openArray[DevEnvShellOp] = []):
    seq[DevEnvShellOp] =
  # TODO(io-mon live interpose): when a dev-env artifact carries io-mon's
  # monitor/shim build outputs, the Incremental-Test-Runner M8 live read-file
  # capture expects $IO_MON (the standalone `io-mon` CLI), the binary's dir on
  # PATH, and $REPRO_MONITOR_SHIM_LIB (the interpose shim) to be
  # part of the activated environment — mirroring codetracer/.envrc (POSIX) and
  # env.ps1 (Windows DIY). These are emitted via the artifact's own `shellOps`
  # (deskSetEnv / deskSetPathList) by whatever produces the artifact; this
  # renderer stays generic. The wiring is plumbed in the shell-level activation
  # points (`.envrc`, `env.ps1`); the artifact-driven path is left to the
  # artifact producer. The honest platform gaps (macOS chained-fixups interpose,
  # Linux LD_PRELOAD validation, Windows CreateRemoteThread path) are tracked in
  # io-mon's capture CLI and codetracer/src/ct_test/incremental/io_mon_capture.nim.
  # ``preOps`` carries the bin dirs of packages the recipe declared in
  # ``uses:`` and the engine realized. They are applied BEFORE the recipe's
  # own shellOps, which is the opposite of ``extraOps`` below and for the
  # opposite reason: a provisioned package is the DEFAULT the recipe asked
  # for, so an explicit ``prependPath`` in the same recipe has to be able to
  # sit in front of it. A project whose scripts need a locked virtualenv's
  # interpreter ahead of the toolchain's cannot say so otherwise — which is
  # exactly the order the environment this replaces used.
  result = @[]
  for op in preOps:
    result.add(op)
  for op in artifact.shellOps:
    result.add(op)
  # W2 — ``extraOps`` carries environment the ARTIFACT cannot: the bin dirs of
  # cross-repo ``uses:`` producers whose output a previous ``repro build``
  # already materialized. They are deliberately NOT part of the cached RBDE
  # artifact (a producer's build OUTPUT is not one of the artifact's declared
  # source inputs, so it cannot key the artifact's cache without defeating the
  # M77 prompt-time fast path the key exists to serve). The caller re-derives
  # them at every activation instead — see ``devEnvProducerPins`` in
  # ``repro_cli_support``. They are appended AFTER the recipe's own shellOps so
  # a ``deskPrependPath`` here lands in front of anything the recipe prepended:
  # a declared pin outranks both the recipe's ad-hoc PATH edits and the
  # ambient PATH, which is the whole point of pinning it.
  for op in extraOps:
    result.add(op)
  result.add(metadataOps(artifact, artifactPath))

proc renderPosix*(ops: openArray[DevEnvShellOp]): string =
  result = "# Generated by repro dev-env. Do not edit.\n"
  for op in ops:
    requireEnvName(op.name)
    let sep = if op.separator.len > 0: op.separator else: $PathSep
    case op.kind
    of deskSetEnv, deskSetPathList:
      result.add("export " & op.name & "=" & posixQuote(op.value) & "\n")
    of deskUnsetEnv:
      result.add("unset " & op.name & "\n")
    of deskPrependPath:
      result.add("if [ -n \"${" & op.name & ":-}\" ]; then\n")
      result.add("  export " & op.name & "=" & posixQuote(op.value) &
        posixQuote(sep) & "\"$" & op.name & "\"\n")
      result.add("else\n")
      result.add("  export " & op.name & "=" & posixQuote(op.value) & "\n")
      result.add("fi\n")
    of deskAppendPath:
      result.add("if [ -n \"${" & op.name & ":-}\" ]; then\n")
      result.add("  export " & op.name & "=\"$" & op.name & "\"" &
        posixQuote(sep) & posixQuote(op.value) & "\n")
      result.add("else\n")
      result.add("  export " & op.name & "=" & posixQuote(op.value) & "\n")
      result.add("fi\n")
    of deskSetWorkingDirectory:
      result.add("cd " & posixQuote(op.value) & "\n")

proc renderFish*(ops: openArray[DevEnvShellOp]): string =
  result = "# Generated by repro dev-env. Do not edit.\n"
  for op in ops:
    requireEnvName(op.name)
    case op.kind
    of deskSetEnv, deskSetPathList:
      result.add("set -gx " & op.name & " " & fishQuote(op.value) & "\n")
    of deskUnsetEnv:
      result.add("set -e " & op.name & "\n")
    of deskPrependPath:
      result.add("if set -q " & op.name & "\n")
      result.add("  set -gx " & op.name & " " & fishQuote(op.value) &
        " $" & op.name & "\n")
      result.add("else\n")
      result.add("  set -gx " & op.name & " " & fishQuote(op.value) & "\n")
      result.add("end\n")
    of deskAppendPath:
      result.add("if set -q " & op.name & "\n")
      result.add("  set -gx " & op.name & " $" & op.name & " " &
        fishQuote(op.value) & "\n")
      result.add("else\n")
      result.add("  set -gx " & op.name & " " & fishQuote(op.value) & "\n")
      result.add("end\n")
    of deskSetWorkingDirectory:
      result.add("cd " & fishQuote(op.value) & "\n")

proc renderPowerShell*(ops: openArray[DevEnvShellOp]): string =
  result = "# Generated by repro dev-env. Do not edit.\n"
  for op in ops:
    requireEnvName(op.name)
    let sep = if op.separator.len > 0: op.separator else: $PathSep
    case op.kind
    of deskSetEnv, deskSetPathList:
      result.add("$env:" & op.name & " = " & powerShellQuote(op.value) & "\n")
    of deskUnsetEnv:
      result.add("Remove-Item Env:" & op.name &
        " -ErrorAction SilentlyContinue\n")
    of deskPrependPath:
      result.add("if ($env:" & op.name & ") {\n")
      result.add("  $env:" & op.name & " = " & powerShellQuote(op.value) &
        " + " & powerShellQuote(sep) & " + $env:" & op.name & "\n")
      result.add("} else {\n")
      result.add("  $env:" & op.name & " = " & powerShellQuote(op.value) & "\n")
      result.add("}\n")
    of deskAppendPath:
      result.add("if ($env:" & op.name & ") {\n")
      result.add("  $env:" & op.name & " = $env:" & op.name & " + " &
        powerShellQuote(sep) & " + " & powerShellQuote(op.value) & "\n")
      result.add("} else {\n")
      result.add("  $env:" & op.name & " = " & powerShellQuote(op.value) & "\n")
      result.add("}\n")
    of deskSetWorkingDirectory:
      result.add("Set-Location -LiteralPath " & powerShellQuote(op.value) & "\n")

proc renderPowerShellUnload*(unsetNames: openArray[string];
    removals: openArray[tuple[name, value, separator: string]]): string =
  ## The PowerShell native-shell unload: each removal takes ``value`` out of
  ## the ``separator``-separated list in ``name``, then each of
  ## ``unsetNames`` is removed. The names come from the previous activation's
  ## artifact, the file ``$env:REPRO_DEV_ENV_ARTIFACT`` names, and are
  ## written into ``Remove-Item Env:<name>`` as they are, so one that
  ## ``isPowerShellEnvName`` refuses (``^[A-Za-z_][A-Za-z0-9_]*$``) raises
  ## ``ValueError`` before anything is rendered, as ``renderPowerShell``
  ## refuses it on the way in. Values are ASCII-only literals
  ## (``powerShellAsciiString``).
  for name in @unsetNames & removals.mapIt(it.name):
    if not isPowerShellEnvName(name):
      var shown = ""
      for c in name:
        if c in {' '..'~'}: shown.add(c)
        else: shown.add("\\x" & toHex(ord(c), 2).toLowerAscii)
      raise newException(ValueError,
        "dev-env artifact contains invalid environment variable name: " &
        shown)
  result = "# Reprobuild native shell unload\n"
  if removals.len > 0:
    result.add("function __ReproNativeRemovePath($Name, $Value, $Sep) {\n")
    result.add("  $current = [Environment]::GetEnvironmentVariable($Name, 'Process')\n")
    result.add("  if ($null -eq $current) { return }\n")
    result.add("  $kept = @()\n")
    result.add("  foreach ($part in $current -split [regex]::Escape($Sep)) {\n")
    result.add("    if ($part -ne $Value) { $kept += $part }\n")
    result.add("  }\n")
    result.add("  if ($kept.Count -gt 0) { Set-Item -Path \"Env:$Name\" -Value ($kept -join $Sep) }\n")
    result.add("  else { Remove-Item -Path \"Env:$Name\" -ErrorAction SilentlyContinue }\n")
    result.add("}\n")
    for removal in removals:
      result.add("__ReproNativeRemovePath " &
        powerShellQuote(removal.name) & " " &
        powerShellQuote(removal.value) & " " &
        powerShellQuote(removal.separator) & "\n")
    result.add("Remove-Item Function:__ReproNativeRemovePath -ErrorAction SilentlyContinue\n")
  for name in unsetNames:
    result.add("Remove-Item Env:" & name & " -ErrorAction SilentlyContinue\n")

proc renderDevEnvShellOps*(ops: openArray[DevEnvShellOp];
                           format: DevEnvPrintFormat): string =
  case format
  of depPosix:
    renderPosix(ops)
  of depFish:
    renderFish(ops)
  of depPowerShell:
    renderPowerShell(ops)
  of depJson:
    raise newException(ValueError,
      "json rendering requires the full dev-env artifact")

proc renderDevEnvArtifact*(artifact: DevEnvArtifact; artifactPath = "";
                           format: DevEnvPrintFormat;
                           extraOps: openArray[DevEnvShellOp] = [];
                           preOps: openArray[DevEnvShellOp] = []): string =
  case format
  of depJson:
    toJsonInspection(artifact) & "\n"
  else:
    renderDevEnvShellOps(activationOps(artifact, artifactPath, extraOps, preOps),
      format)

proc baseEnvironment(): StringTableRef =
  # Case-INSENSITIVE on Windows, where environment variable names are.
  #
  # With a case-sensitive table the ambient `Path` and an op naming `PATH`
  # become two separate entries, and the child receives a block containing
  # both. A shell that does its own linear lookup (bash) finds the one it
  # wants and appears to work; `cmd.exe` does not, so a dev-env TASK could
  # fail to see tools that a dev-env EXEC in the same environment resolved
  # perfectly — the two surfaces disagreeing about the same activation.
  #
  # POSIX environment names ARE case-sensitive, so the distinction is kept
  # there rather than normalised away globally. `process_env` holds that
  # choice for every caller.
  inheritedEnvTable()

proc samePathEntry(a, b: string): bool =
  ## Element equality for a PATH list.
  ##
  ## Element-wise, not substring: ``C:/store/p/ab/bin`` is a substring of
  ## ``C:/store/p/abc/bin`` and is not the same entry. Case-insensitive on
  ## Windows, where the filesystem is, so the same directory reached under a
  ## different spelling still counts as the same entry.
  when defined(windows):
    cmpIgnoreCase(a, b) == 0
  else:
    a == b

proc withoutPathEntry(list, entry, sep: string): string =
  ## ``list`` with every occurrence of ``entry`` removed.
  var kept: seq[string] = @[]
  for element in list.split(sep):
    if not samePathEntry(element, entry):
      kept.add(element)
  kept.join(sep)

proc applyShellOp*(env: StringTableRef; op: DevEnvShellOp;
                   workingDirectory: var string) =
  ## Apply one activation op to ``env``.
  ##
  ## Exported so the PATH-ordering semantics can be asserted directly. They
  ## are not obvious from either side: prepending has to MOVE rather than add
  ## (activations nest, and duplicates cross cmd.exe's environment-block
  ## limit) and has to move rather than skip (a recipe prepends precisely to
  ## reorder). Testing that through a whole activation would exercise the
  ## artifact reader far more than the rule.
  requireEnvName(op.name)
  let sep = if op.separator.len > 0: op.separator else: $PathSep
  case op.kind
  of deskSetEnv, deskSetPathList:
    env[op.name] = op.value
  of deskUnsetEnv:
    env.del(op.name)
  of deskPrependPath:
    # MOVE to the front, rather than add: drop any existing occurrence and
    # put the entry first.
    #
    # Both halves matter. Adding unconditionally is not idempotent, and
    # activations NEST — a `just` recipe whose shell is `repro exec -- bash`
    # re-enters the environment it is already inside, and each re-entry
    # added the same thirty-five entries again. Two levels is 3.6 KB of
    # duplicate PATH, which on Windows is enough to cross cmd.exe's
    # 8191-character truncation on its own.
    #
    # But SKIPPING an entry that is already present is wrong for the
    # opposite reason, and it is the subtler bug: a recipe prepends
    # precisely to change ORDER. Agent Harbor's MSVC contribution puts the
    # Visual Studio toolset ahead of msys's `usr/bin`, because Git for
    # Windows ships a POSIX `link` there and rustc's linker step otherwise
    # dies with `/usr/bin/link: extra operand '...rcgu.o'` — a coreutils
    # usage error from a program that is not a linker. On a host that
    # already carries Visual Studio somewhere in its ambient PATH, "already
    # present, leave it alone" turned that contribution into a no-op and
    # brought the failure back.
    let current = env.getOrDefault(op.name)
    env[op.name] =
      if current.len == 0:
        op.value
      else:
        let rest = current.withoutPathEntry(op.value, sep)
        if rest.len == 0: op.value else: op.value & sep & rest
  of deskAppendPath:
    # The mirror: move to the end, for the same two reasons.
    let current = env.getOrDefault(op.name)
    env[op.name] =
      if current.len == 0:
        op.value
      else:
        let rest = current.withoutPathEntry(op.value, sep)
        if rest.len == 0: op.value else: rest & sep & op.value
  of deskSetWorkingDirectory:
    if op.value.len > 0:
      workingDirectory = op.value
      env["PWD"] = op.value

proc declaresMsvcConsumer(artifact: DevEnvArtifact): bool =
  for profile in artifact.toolProfiles:
    if profile.activityRequirements.allIt(it in artifact.selectedActivities) and
        isMsvcConsumerTool(profile.logicalName):
      return true

proc mergeDevEnvWithMsvcEnv*(artifact: DevEnvArtifact;
                            environment: StringTableRef;
                            platformEnv: MsvcDevEnv;
                            hostCpu: string): StringTableRef =
  ## Merge an existing host facility below caller and recipe overrides. Keep
  ## this Windows-semantic merge pure so its precedence and architecture
  ## boundary can be checked on hosts without Visual Studio installed.
  ## The existing platform locator activates x64 only; this does not extend
  ## that locator to native ARM or attach MSVC to a MinGW-only environment.
  result = newStringTable(modeCaseInsensitive)
  for key, value in environment.pairs:
    result[key] = value
  if hostCpu notin ["amd64", "x86_64"] or
      not artifact.declaresMsvcConsumer():
    return
  var entries: seq[string] = @[]
  for key, value in environment.pairs:
    entries.add(key & "=" & value)
  for entry in mergeActionEnvWithMsvcEnv(platformEnv, entries):
    let eq = entry.find('=')
    if eq > 0:
      result[entry[0 ..< eq]] = entry[eq + 1 .. ^1]

proc activatedEnvironment*(artifact: DevEnvArtifact; artifactPath = "";
                           defaultWorkingDirectory = "";
                           extraOps: openArray[DevEnvShellOp] = [];
                           preOps: openArray[DevEnvShellOp] = []):
    tuple[env: StringTableRef; workingDirectory: string] =
  result.env = baseEnvironment()
  result.workingDirectory =
    if defaultWorkingDirectory.len > 0:
      defaultWorkingDirectory
    else:
      artifact.projectRoot
  for op in activationOps(artifact, artifactPath, extraOps, preOps):
    result.env.applyShellOp(op, result.workingDirectory)
  when defined(windows) and defined(amd64):
    if artifact.declaresMsvcConsumer():
      # Merge the final recipe environment: ordinary explicit values win,
      # while replaced search lists retain the MSVC-owned tool directories.
      # This activates an existing facility, not DSL/package provisioning.
      result.env = mergeDevEnvWithMsvcEnv(artifact, result.env,
        activateMsvcDevEnv(), hostCPU)

proc containsPathSeparator(value: string): bool =
  value.contains(DirSep) or value.contains(AltSep)

proc executableCandidate(dir, name, workingDirectory: string): string =
  let base =
    if dir.isAbsolute or workingDirectory.len == 0:
      dir
    else:
      workingDirectory / dir
  when defined(windows):
    if splitFile(name).ext.len == 0:
      for ext in [".exe", ".cmd", ".bat"]:
        let withExt = base / addFileExt(name, ext)
        if fileExists(withExt):
          return withExt
  let direct = base / name
  if fileExists(direct):
    return direct
  ""

proc resolveFromActivatedPath*(command: string; env: StringTableRef;
                              workingDirectory: string): string =
  if command.len == 0 or command.containsPathSeparator():
    return command
  let pathValue = env.getOrDefault("PATH")
  for dir in pathValue.split(PathSep):
    if dir.len == 0:
      continue
    let candidate = executableCandidate(dir, command, workingDirectory)
    if candidate.len > 0:
      return candidate
  command

proc resolveFromCallerPath*(command: string): string =
  ## The absolute file the CALLER's environment names by ``command``, or ""
  ## when it names none. This is how the shells that ``repro`` itself chooses
  ## are found -- the interactive shell of ``repro shell`` and the shell that
  ## runs a development-environment task -- as opposed to the command a user
  ## asks to run, which ``resolveFromActivatedPath`` looks up on the
  ## ACTIVATED ``PATH``. A shell is the caller's choice (``--shell``,
  ## ``$SHELL``, ``$COMSPEC``), not something the environment provides, so it
  ## is found where the caller would find it.
  ##
  ## The lookup is made here, before the start, and never by the operating
  ## system. Its own lookup is made after the start has changed into the
  ## development environment's working directory (``startProcess`` with a
  ## ``workingDir`` on POSIX), reaches that directory through an empty
  ## ``PATH`` entry, and on Windows (``CreateProcessW`` without an
  ## application name) also searches the engine's directory, the current
  ## directory and the system directories. Each of those can start a file
  ## that neither ``PATH`` provides, such as one in the project.
  ##
  ## - A name written with a directory (``./zsh``, ``bin/zsh``, an absolute
  ##   path) names a file under the CALLER's current directory.
  ## - A bare name is looked up on the caller's ``PATH`` only. An empty entry
  ##   is ignored, so it never stands for the current directory; a relative
  ##   entry is taken under the caller's current directory. On POSIX only an
  ##   executable file matches, as ``execvp`` requires. On Windows a name with
  ##   no extension is tried with ``.exe``, ``.cmd`` and ``.bat`` first.
  if command.len == 0:
    return ""
  if command.containsPathSeparator():
    return absolutePath(command)
  let callerDirectory = getCurrentDir()
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0:
      continue
    let candidate = executableCandidate(dir, command, callerDirectory)
    if candidate.len == 0:
      continue
    when defined(posix):
      if access(candidate.cstring, X_OK) != 0:
        continue
    return absolutePath(candidate, callerDirectory)
  ""

proc callerShellExecutable*(shell: string): string =
  ## ``resolveFromCallerPath`` for a shell that is about to be started: the
  ## absolute file, or an ``OSError`` (code 2: ENOENT on POSIX,
  ## ERROR_FILE_NOT_FOUND on Windows) naming the shell when the caller's
  ## environment does not provide it. A shell that cannot be found is never
  ## handed to the operating system's lookup instead.
  if shell.len == 0:
    raise newException(ValueError, "dev-env shell path is empty")
  result = resolveFromCallerPath(shell)
  if result.len == 0:
    raiseOSError(OSErrorCode(2), "cannot find the shell '" & shell &
      "' on the caller's PATH")

proc runActivatedCommand*(artifact: DevEnvArtifact; artifactPath: string;
                          command: openArray[string];
                          defaultWorkingDirectory = "";
                          extraOps: openArray[DevEnvShellOp] = [];
                          preOps: openArray[DevEnvShellOp] = []): int =
  if command.len == 0:
    raise newException(ValueError, "dev-env command is empty")
  let activation = activatedEnvironment(artifact, artifactPath,
    defaultWorkingDirectory, extraOps, preOps)
  var childArgs: seq[string] = @[]
  for i in 1 ..< command.len:
    childArgs.add(command[i])
  let executable = resolveFromActivatedPath(command[0], activation.env,
    activation.workingDirectory)
  var process = startProcess(executable,
    args = childArgs,
    env = activation.env,
    workingDir = activation.workingDirectory,
    options = {poUsePath, poParentStreams})
  result = process.waitForExit()
  process.close()

proc execActivatedCommand*(artifact: DevEnvArtifact; artifactPath: string;
                           command: openArray[string];
                           defaultWorkingDirectory = "";
                           extraOps: openArray[DevEnvShellOp] = [];
                           preOps: openArray[DevEnvShellOp] = []): int =
  ## Replace the caller with one activated command on POSIX, preserving its
  ## PID and direct signal/exit status for supervisors. Use
  ## ``runActivatedCommand`` when the library caller needs to resume afterward.
  ## Windows has no equivalent process replacement, so it retains spawn/wait.
  when not defined(posix):
    return runActivatedCommand(artifact, artifactPath, command,
      defaultWorkingDirectory, extraOps, preOps)
  else:
    if command.len == 0:
      raise newException(ValueError, "dev-env command is empty")
    let activation = activatedEnvironment(artifact, artifactPath,
      defaultWorkingDirectory, extraOps, preOps)
    let executable = resolveFromActivatedPath(command[0], activation.env,
      activation.workingDirectory)
    # A bare unresolved name must not accidentally execute a file in cwd
    # when cwd is absent from the activated PATH.
    if not executable.containsPathSeparator():
      raiseOSError(OSErrorCode(ENOENT), "cannot execute " & command[0])
    var environment: seq[string] = @[]
    for key, value in activation.env.pairs:
      environment.add(key & "=" & value)
    let previousDirectory = getCurrentDir()
    let argv = allocCStringArray(command)
    let envp = allocCStringArray(environment)
    try:
      if activation.workingDirectory.len > 0:
        setCurrentDir(activation.workingDirectory)
      stdout.flushFile()
      stderr.flushFile()
      # execve uses the activated environment explicitly: mutating the
      # engine's ambient environment first could leave a library caller in a
      # partially activated state if replacement fails.
      discard execve(executable.cstring, argv, envp)
      let error = osLastError()
      raiseOSError(error, "cannot execute " & command[0])
    finally:
      deallocCStringArray(argv)
      deallocCStringArray(envp)
      setCurrentDir(previousDirectory)

proc spawnActivatedShell*(artifact: DevEnvArtifact; artifactPath,
                          shellPath: string;
                          defaultWorkingDirectory = "";
                          extraOps: openArray[DevEnvShellOp] = [];
                          preOps: openArray[DevEnvShellOp] = []): int =
  ## Start ``shellPath`` interactively in the activated environment and wait
  ## for it. The shell is the caller's choice, so it is found on the caller's
  ## side (``callerShellExecutable``) before anything is started; a shell the
  ## caller's environment does not provide raises ``OSError``.
  let shellExecutable = callerShellExecutable(shellPath)
  let activation = activatedEnvironment(artifact, artifactPath,
    defaultWorkingDirectory, extraOps, preOps)
  var process = startProcess(shellExecutable,
    env = activation.env,
    workingDir = activation.workingDirectory,
    options = {poParentStreams})
  result = process.waitForExit()
  process.close()
