## Pure binding-decision algorithm (M57 spec §"Binding Decision Algorithm")
## and the deterministic POSIX launcher-script generator used by Linux
## strategy 3 and macOS strategy 3.
##
## The binding decision is platform-driven but EVALUATED ON THE HOST
## that emits the plan — it does NOT depend on the platform the launcher
## runs on. The launch plan records the chosen strategy so a downstream
## activation step can materialize the right artifact deterministically.
##
## The script generator reads one fact from disk: on Linux, the ELF loader
## (``PT_INTERP``) the plan's executable names, which its realized prefix
## fixes. Every writer of a POSIX launcher (home apply, rollback
## re-materialization, remote activation) calls it, so they agree on it.

import std/[os, strutils]

import ./elf
import ./types

type
  BindingInput* = object
    ## Inputs the realization step hands to `decideBinding`. They are
    ## kept small because none of them are dynamic — they all come from
    ## the adapter receipt and the realized prefix layout.
    platform*: string                ## "linux" | "macos" | "windows"
    realizedPrefix*: string          ## absolute path on disk
    executablePath*: string          ## absolute path inside realizedPrefix
    dependencyDirs*: seq[string]     ## absolute paths to dep libdirs
    canRewriteBinary*: bool          ## adapter-provided: does the binary
                                     ## tolerate `RUNPATH`/`LC_RPATH`
                                     ## rewriting (Reprobuild-built or
                                     ## tarball-extracted binaries can;
                                     ## code-signed macOS binaries cannot)
    canUseOriginRelative*: bool      ## true when the realized prefix
                                     ## exposes a stable adjacency layout
                                     ## (typical for a projected runtime
                                     ## image)
    isAppLocalLayout*: bool          ## Windows only: every dep DLL is
                                     ## already next to the executable
    hasProjectedImage*: bool         ## Windows strategy 3 / macOS strat 2

  BindingDecision* = object
    binding*: LaunchPlanBindingKind
    runtimeLibraryDirs*: seq[string] ## what the launcher/loader should
                                     ## consult — EXACT, no widening
    notes*: string                   ## free-form explanation surfaced to
                                     ## `repro launch-plan show`

proc decideBinding*(inp: BindingInput): BindingDecision =
  ## Implements the per-platform preference order from the spec. The
  ## result is deterministic in its inputs — content-addressing depends
  ## on this property.
  case inp.platform
  of "linux":
    if inp.canRewriteBinary:
      return BindingDecision(binding: lbkLinuxRunpathExact,
        runtimeLibraryDirs: inp.dependencyDirs,
        notes: "strategy 1: embedded RUNPATH at exact dep dirs")
    if inp.canUseOriginRelative:
      return BindingDecision(binding: lbkLinuxOriginRelative,
        runtimeLibraryDirs: @["$ORIGIN"],
        notes: "strategy 2: $ORIGIN-relative RUNPATH (projected layout)")
    return BindingDecision(binding: lbkLinuxScript,
      runtimeLibraryDirs: inp.dependencyDirs,
      notes: "strategy 3: POSIX launcher script (fallback)")
  of "macos":
    if inp.canRewriteBinary:
      return BindingDecision(binding: lbkMacosRpathRewrite,
        runtimeLibraryDirs: inp.dependencyDirs,
        notes: "strategy 1: @rpath + install-name rewriting")
    if inp.canUseOriginRelative:
      return BindingDecision(binding: lbkMacosLoaderPath,
        runtimeLibraryDirs: @["@loader_path"],
        notes: "strategy 2: @loader_path inside projection")
    return BindingDecision(binding: lbkMacosScript,
      runtimeLibraryDirs: inp.dependencyDirs,
      notes: "strategy 3: bash launcher (ambient DYLD_LIBRARY_PATH)")
  of "windows":
    if not inp.isAppLocalLayout and not inp.hasProjectedImage:
      return BindingDecision(binding: lbkWindowsLauncher,
        runtimeLibraryDirs: inp.dependencyDirs,
        notes: "strategy 1: native PE launcher + AddDllDirectory per dep")
    if inp.isAppLocalLayout:
      return BindingDecision(binding: lbkWindowsAppLocal,
        runtimeLibraryDirs: @[],
        notes: "strategy 2: app-local DLL layout (no extra search dirs)")
    return BindingDecision(binding: lbkWindowsProjection,
      runtimeLibraryDirs: inp.dependencyDirs,
      notes: "strategy 3: projected runtime image")
  else:
    raise newException(ValueError,
      "unknown platform for binding decision: " & inp.platform)

# ---------------------------------------------------------------------------
# POSIX launcher script generator (strategy 3 on Linux and macOS)
# ---------------------------------------------------------------------------

proc shellEscape(s: string): string =
  ## Single-quote a string for `sh`. Inside single quotes the only
  ## metacharacter is `'` itself, which we close-quote, escape, and
  ## reopen-quote. This produces a byte-stable output for any input.
  result = "'"
  for ch in s:
    if ch == '\'':
      result.add("'\\''")
    else:
      result.add(ch)
  result.add("'")

proc scopedLibraryPathLoader*(executablePath: string): string =
  ## The dynamic loader a Linux strategy-3 launcher starts
  ## ``executablePath`` through, so that the launch plan's runtime library
  ## directories reach that one process and none of the processes it
  ## starts; "" when the executable cannot be started that way.
  ##
  ## ``LD_LIBRARY_PATH`` is searched before every object's ``DT_RUNPATH``
  ## and is inherited by every descendant, so exporting the directories
  ## would rebind any RUNPATH-bound program the command runs to a library
  ## of the same soname in them. The loader's ``--library-path`` applies to
  ## the process it loads and is not inherited. glibc's ``ld.so`` and musl's
  ## ``ld-musl-*`` both accept it when run as a command; another loader, a
  ## missing one, a static executable and a shebang script get "" and the
  ## exported variable, the compatibility fallback.
  let interp = elfProgramInterpreter(executablePath)
  if interp.len == 0 or not interp.isAbsolute or
      not fileExists(interp):
    return ""
  let base = interp.extractFilename
  if base.startsWith("ld-linux") or base.startsWith("ld64.so") or
      base.startsWith("ld.so") or base.startsWith("ld-musl-"):
    interp
  else:
    ""

proc generatePosixLauncherScript*(plan: LaunchPlan; pathVar: string): string =
  ## Generate the strategy-3 launcher script bytes deterministically.
  ## Two identical `LaunchPlan` records produce byte-identical scripts.
  ## `pathVar` is `LD_LIBRARY_PATH` on Linux and `DYLD_LIBRARY_PATH` on
  ## macOS — the caller picks based on the chosen binding.
  ##
  ## The runtime library directories are for the launched program only. On
  ## Linux the script starts that program through its own dynamic loader
  ## with ``--library-path`` (``scopedLibraryPathLoader``), so the programs
  ## it runs inherit the caller's environment unchanged and a RUNPATH-bound
  ## one binds its own libraries. The search the program itself gets is the
  ## one the exported variable gave it: the plan's directories, then the
  ## caller's ``LD_LIBRARY_PATH``. Its ``argv[0]`` is the executable path,
  ## as with ``exec``; ``/proc/self/exe`` names the loader. Where that form
  ## is not available (macOS, an executable no supported loader can start)
  ## the directories are prepended to ``pathVar`` and exported.
  doAssert isPosixScriptBinding(plan.binding),
    "generatePosixLauncherScript: plan binding is " & $plan.binding
  # The kernel recognizes interpreter scripts only when #! starts the file.
  result = "#!/bin/sh\n"
  result.add(LaunchScriptMagicPosix & "\n")
  result.add("# command: " & plan.exportedCommand & "\n")
  result.add("# realizedPrefix: " & plan.realizedPrefix & "\n")
  result.add("# strategy: " & $plan.binding & "\n")
  # The exact dependency dirs. The script MUST NOT widen the search —
  # every dir comes straight from plan.runtimeLibraryDirs in order,
  # joined with ':'.
  var joined = ""
  for i, d in plan.runtimeLibraryDirs:
    if i > 0: joined.add(':')
    joined.add(d)
  let loader =
    if plan.runtimeLibraryDirs.len > 0 and plan.binding == lbkLinuxScript and
        pathVar == "LD_LIBRARY_PATH":
      scopedLibraryPathLoader(plan.executablePath)
    else:
      ""
  if plan.runtimeLibraryDirs.len > 0 and loader.len == 0:
    result.add(pathVar & "=" & shellEscape(joined) & "${" & pathVar & ":+:${" &
      pathVar & "}}\n")
    result.add("export " & pathVar & "\n")
  for eb in plan.environmentBindings:
    case eb.kind
    of ebkSet:
      result.add(eb.name & "=" & shellEscape(eb.value) & "\n")
      result.add("export " & eb.name & "\n")
    of ebkPrepend:
      result.add(eb.name & "=" & shellEscape(eb.value) & "${" & eb.name &
        ":+:${" & eb.name & "}}\n")
      result.add("export " & eb.name & "\n")
    of ebkAppend:
      result.add(eb.name & "=${" & eb.name & ":+${" & eb.name & "}:}" &
        shellEscape(eb.value) & "\n")
      result.add("export " & eb.name & "\n")
    of ebkUnset:
      result.add("unset " & eb.name & "\n")
  if plan.hasWorkingDirectory:
    result.add("cd " & shellEscape(plan.workingDirectory) & "\n")
  # Build the static-arg vector; passthrough is "$@".
  var execLine = "exec "
  if loader.len > 0:
    # The loader's own search path, not an environment variable: the
    # caller's value is appended for this process and left untouched for
    # the processes it starts. Double-quoted so it is one argument.
    execLine.add(shellEscape(loader) & " --library-path " &
      shellEscape(joined) & "\"${" & pathVar & ":+:${" & pathVar & "}}\" ")
  execLine.add(shellEscape(plan.executablePath))
  for arg in plan.arguments:
    execLine.add(' ')
    execLine.add(shellEscape(arg))
  execLine.add(" \"$@\"\n")
  result.add(execLine)
