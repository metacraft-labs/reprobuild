## The width of an action that starts a parallel tool.
##
## A build tool that runs its own children in parallel (cargo and the rustc
## processes under it, a Nim compile and the C compilers it starts, make,
## ninja, cmake --build, meson compile, a test binary's worker threads) is a
## process tree, not one process. An edge for it that asks for the one-slot
## default is admitted as one slot and then uses every core the tool finds, so
## moving a project onto Reprobuild would not bound it.
##
## So the standard library's typed tools are SIZED: the edge a typed call
## records asks RunQuota for a width RANGE and names the flag through which the
## tool takes its parallelism. The engine writes the GRANTED width after that
## flag when the lease is granted (``repro_runquota.applyGrantedWidth``), so
## the tool runs exactly as wide as RunQuota allows and not as wide as the
## host is.
##
## WHY A FLAG AND NOT A JOBSERVER. Every tool in the table below is either the
## jobserver of its own children (cargo, make, ninja, cmake --build and meson
## compile hand their children a jobserver sized by the flag, so a build
## script's ``make`` or ``cc`` stays inside the width too) or has none to
## follow (a Nim compile takes ``--parallelBuild:N``, a test binary
## ``--test-threads N``, and so does cargo nextest; ``playwright test`` takes
## ``--workers N``). Given the width as a flag,
## none of them needs the
## engine to serve tokens as well, and a launched tool that cannot be
## reconfigured is not an action of this table. RunQuota's own jobserver
## (``runquota jobserver``) serves the commands that cannot take a flag; an
## action's own tree reaches it through ``RUNQUOTA_PARENT_LEASE``.
##
## WHERE THE NUMBERS COME FROM. The minimum is one slot: the edge can always
## run narrow. The preferred width is a fixed ``SizedPreferredSlots`` until the
## learned peak of the edge's command shape is served by the daemon (RunQuota
## protocol, CPU profiles); RunQuota grants the widest free width in the range,
## never above its budget, so a preferred width above the host only means "as
## wide as is free".
##
## The width is not what the action is: it never changes what the tool writes.
## It is not part of the engine's action key (``BuildAction.cpuMinMilli``); the
## payload that carries it is, so a change to this table re-runs the sized
## edges once.

# A leaf on purpose: ``runtime_core`` is an include file of the umbrella
# module, so this module cannot name its types. It takes the call's identity
# as plain strings.

const
  SizedMinMilli* = 1000'u32
    ## One slot: a sized edge can always run, narrowly.

  SizedPreferredSlots* = 64'u32
    ## The fixed preferred width of a sized edge, in whole slots.

  SizedPreferredMilli* = SizedPreferredSlots * 1000'u32

  MaxDeclaredSlots* = 4096
    ## The widest preferred width a recipe may declare (``declaredWidth``).
    ## RunQuota grants at most what is free, so a wider preferred width
    ## asks for nothing more; a larger number is a typo, not a request.

type
  SizedWidth* = object
    ## ``flag`` is empty for an unsized call.
    minMilli*: uint32
    preferredMilli*: uint32
    flag*: string

func sized(flag: string): SizedWidth =
  SizedWidth(minMilli: SizedMinMilli, preferredMilli: SizedPreferredMilli,
    flag: flag)

func sizedWidthByFlag*(flag: string): SizedWidth =
  ## The width range of an edge that is not a typed call but runs a parallel
  ## tool whose width flag the caller names (the standard provider's cargo
  ## delegation passes `-j` to its helper, which hands it to cargo). The same
  ## range as a typed call gets; an empty `flag` is the unsized value.
  if flag.len == 0: SizedWidth() else: sized(flag)

func declaredWidth*(base: SizedWidth; actionId: string;
                    slots: Slice[int]): SizedWidth =
  ## ``base`` with the width range a recipe declared (``buildAction``'s
  ## ``width = min..preferred``, in whole slots), or ``base`` unchanged for
  ## the default ``0..0``. Build-Engine-And-Scheduler.md, "Negotiated
  ## widths", "A recipe declares an edge's width".
  ##
  ## Raises ``ValueError`` naming ``actionId`` for a range on an edge with no
  ## width flag (the grant reaches a command only through its flag, so the
  ## range would ask RunQuota for slots no process is told to use), and for
  ## a range that is not ``1 <= min <= preferred <= MaxDeclaredSlots``.
  if slots.a == 0 and slots.b == 0:
    return base
  if base.flag.len == 0:
    raise newException(ValueError, "action " & actionId & " declares " &
      "width = " & $slots.a & ".." & $slots.b & " but no width flag: " &
      "name the flag that takes the grant with `sizedBy`, or call the " &
      "typed tool")
  if slots.a < 1 or slots.a > slots.b or slots.b > MaxDeclaredSlots:
    raise newException(ValueError, "action " & actionId & " declares " &
      "width = " & $slots.a & ".." & $slots.b & ": the range must be " &
      "min..preferred whole slots with 1 <= min <= preferred <= " &
      $MaxDeclaredSlots)
  SizedWidth(minMilli: uint32(slots.a) * 1000'u32,
    preferredMilli: uint32(slots.b) * 1000'u32, flag: base.flag)

func sizedWidthFor*(packageName, executableName, subcommand: string;
                    argumentNames: openArray[string]): SizedWidth =
  ## The width range and flag of the edge that a typed call records, or the
  ## zero value (no flag, no range: the one-slot default) for a call that
  ## starts a single process. `argumentNames` are the names of the arguments
  ## the call supplied a value for.
  ##
  ## Keyed on the typed tool's package, its executable's binary name and the
  ## subcommand, because those are what the generated wrappers stamp on every
  ## call (``publicCliCall(pkg.packageName, exe.binaryName, cmd.name, ...)``).
  ## A value the call already gives the flag is kept by the engine when it is
  ## within the grant and lowered to the grant otherwise.
  case packageName
  of "cargo":
    if executableName == "cargo":
      # ``-j`` is cargo's own width. cargo serves the jobserver of its rustc
      # processes and build scripts, so one flag bounds the tree.
      if subcommand in ["build", "install", "test"]:
        return sized("-j")
    elif executableName == "cargo-test-binary" and subcommand == "run":
      # The test-binary edge is a libtest process: its width is its worker
      # threads.
      return sized("--test-threads")
  of "cargo-nextest":
    # `cargo nextest run` runs one process per test, `--test-threads` at a
    # time. `list`, `archive` and the other subcommands start one process.
    if executableName == "cargo-nextest" and subcommand == "nextest" and
        "run" in argumentNames:
      return sized("--test-threads")
  of "nim":
    if executableName == "nim" and subcommand in ["c", "cpp", "objc"]:
      # The C backend: one C compiler process per module, N at a time.
      return sized("--parallelBuild:")
  of "ninja":
    # `ninja -t <tool>` runs one of ninja's own subtools, not a build.
    if executableName == "ninjaBin" and "tool" notin argumentNames:
      return sized("-j")
  of "make":
    if executableName == "makeBin":
      return sized("-j")
  of "cmake":
    if executableName == "cmakeBin" and subcommand == "build":
      # A recipe that spelled its width as `--parallel N` keeps that
      # spelling, so the grant replaces its value instead of arriving as a
      # second, competing flag.
      return sized(if "parallel" in argumentNames: "--parallel" else: "-j")
  of "meson":
    if executableName == "mesonBin" and subcommand == "compile":
      return sized("-j")
  of "playwright":
    # `playwright test` starts `--workers` worker processes, each running one
    # test file's tests at a time; its default is half the logical CPUs. The
    # grant bounds the workers, not the browsers a test launches in one.
    if executableName == "playwright" and subcommand == "test":
      return sized("--workers")
  else:
    discard

func stateDependentPeakFor*(packageName, executableName, subcommand: string;
                            argumentNames: openArray[string]): bool =
  ## Whether the edge a typed call records runs a tool whose PEAK MEMORY
  ## DEPENDS ON STATE THE COMMAND DOES NOT NAME, so that RunQuota must not
  ## cap it from its history (``BuildActionDef.stateDependentPeak``; RunQuota
  ## protocol minor ``StateDependentPeakMinor``). Keyed as ``sizedWidthFor``.
  ##
  ## cargo is the case: its target directory decides whether a run compiles
  ## every crate or finds them all fresh. Measured with cargo 1.95 on
  ## codetracer's plugin host engine, a cold compile peaks at 1.3 GiB and an
  ## up-to-date rerun at 25.4 MiB, with the same command line, so a cap
  ## learned from the reruns killed the next compile. Every cargo subcommand
  ## the typed tools
  ## declare builds in that directory, and so does ``cargo nextest run``.
  ## The test-binary edge (``cargo-test-binary``) runs a built binary and
  ## keeps no state, so it is not one.
  case packageName
  of "cargo":
    executableName == "cargo" and subcommand in ["build", "install", "test"]
  of "cargo-nextest":
    executableName == "cargo-nextest" and subcommand == "nextest" and
      "run" in argumentNames
  else:
    false
