import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

package sh:
  provisioning:
    nixPackage "nixpkgs#bash", executablePath = "bin/sh",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: `sh` is the MSYS shell Git for Windows ships at
    # `usr/bin/sh.exe`, through Scoop's `main/git` or the pinned PortableGit
    # archive.
    #
    # NOT `bin/sh.exe`. That is Git for Windows' launcher, and it rewrites
    # PATH to `/mingw64/bin:/usr/bin:$HOME/bin:<incoming>` before starting
    # the shell, so every action run through `sh` searched the user's
    # `%USERPROFILE%\bin` ahead of its declared tools. The action's PATH is
    # then not the one its tool graph composed, and its portable fingerprint
    # is refused because the probes land outside every logical root
    # (reprobuild-pm issues/
    # 2026-11-11-windows-sh-and-bash-arms-run-the-git-wrapper-which-puts-home-bin-on-path.md).
    # `usr/bin/sh.exe` leaves PATH as given. Its directory still puts the
    # MSYS userland on PATH, as the launcher did. The launcher's
    # `mingw64/bin` is gone, so a script that runs `curl` or `xz` must
    # declare them. The launcher also set `MSYSTEM=MINGW64`, which the stdlib
    # now declares on the actions instead; see `ShellHostSystemEnv` below.
    # `tests/integration/t_windows_sh_leaves_path_unchanged.nim` guards both.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/sh.exe",
      requiresExecutionProfileChecksum = false)
    # `version` is the shell's, not Git's: `usr/bin/sh.exe --version`
    # reports bash 5.3.9.
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/sh.exe",
      version = "5.3.9",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

  executable sh:
    cli:
      # DA-6 -- THE CAPTURE-BREADTH DECLARATION for the shell: FULL CAPTURE, and
      # this is the tool for which the declaration is least optional.
      #
      # THE CLAIM: every `sh` action asks io-mon for EVERY event category, and
      # no narrowing is available to this package at any time, for any shell
      # edge, for a reason that is structural rather than a matter of degree.
      #
      # WHY IT IS TRUE. A capture-breadth declaration is a claim about what a
      # TOOL's process tree does. For a compiler the action and the tree
      # coincide -- the tree under `nim` is nim, gcc and ld -- so `nim.nim` can
      # say what nim's randomness is for and what its temp names derive from.
      # For an INTERPRETER the tree is chosen by the SCRIPT, at run time, by
      # someone this file has never met. `sh` guarantees NOTHING about what runs
      # under it, so there is no category it can vouch for.
      #
      # This is the same argument, on the same mechanism, that this file already
      # makes for refusing the entropy blessing below: "the engine's policy is
      # ACTION-scoped while the evidence is PROCESS-TREE-scoped". A narrowing
      # here would be the identical mistake one axis over -- a claim about every
      # program a script chooses to run, made by somebody who cannot make it --
      # and the ambient reads are exactly where it would bite, because
      # `mrTimeRead` is what a `date > out.txt` gate emits and nothing else
      # records.
      #
      # WHAT THIS COVERS THAT HAS NO PACKAGE OF ITS OWN. `nix build` is the case
      # worth naming. A `nix build` edge is hermetic BY CONSTRUCTION, so
      # monitoring it is near-pure overhead -- and it is also the ONLY CHECK
      # THAT THE HERMETICITY HELD. The records that would witness a breach are
      # precisely the ones a narrowing removes: `ecEnvReads` for `NIX_PATH` /
      # `NIX_CONFIG` / `TMPDIR` read by the outer client, `ecFileReads` for
      # `/etc/nix/nix.conf` and a `--impure` evaluation reaching outside the
      # flake, `ecAmbientReads` for a clock read in the outer process, and
      # `ecProcessTree` for the daemon hand-off. "Hermetic, therefore do not
      # look" is the argument that makes the hermeticity unfalsifiable. And
      # there is no `packages/nix.nim` declaration to write it on -- that file is
      # provisioning-only, see the note at its head -- because a `nix build`
      # edge in a recipe is a `shell()` edge, so `sh` is where its declaration
      # lands and this is it.
      #
      # SCOPE. It changes what is asked for, not what is trusted (the required
      # side is derived from the same answer), not the entropy blessing refused
      # below, and no cache key.
      #
      # `shell()` NEEDS THE SAME DECLARATION SEPARATELY. It is hand-written and
      # defaults its own `dependencyPolicy` parameter, so what is written here
      # reaches only the GENERATED `sh(command = ...)` wrapper -- the same split
      # route the blessing has. Both are asserted separately in
      # `reprobuild/tests/integration/t_da6_tool_capture_breadth_declarations.nim`.
      dependencyPolicy automaticMonitor,
        captureBreadth = fullCapture

      # DELIBERATELY NOT BLESSED -- and note that a blessing written HERE
      # would not even reach the edges it would be written for.
      #
      # `shell(command = "bash <script>")` below is the tool identity of
      # every `bash <script>` build edge -- CodeTracer's ten shell gates
      # included -- and those edges publish no action-cache entry purely
      # because an `mrNonDeterministic` record lands in their captures. The
      # obvious fix is `nonDeterminism entropyBlessed` on this line.
      #
      # IT WOULD DO NOTHING. Measured: adding it here makes the GENERATED
      # wrapper (`sh(command = ..., args = ...)`) come back
      # `ndpEntropyBlessed`, and leaves `shell()` at `ndpUnblessed` -- the
      # blessing is spliced into the generated wrapper's
      # `recordToolInvocation` call, and `shell()` is HAND-WRITTEN and calls
      # `recordToolInvocation` itself without passing one. It is the same
      # route `dependencyPolicy` already fails to survive for `nim.c` (see
      # `tests/t_nim_entropy_blessing.nim`'s header). So an author who
      # blesses the shell here sees no change, reads it as broken plumbing,
      # and repairs it -- which is how the waiver would actually get made,
      # by someone who by then believes they are only fixing a leak.
      #
      # It is unsound. Measured with io-mon @87143d62 on both the Linux
      # `linux-preload-hooks` and the Windows `windows-interpose-hooks`
      # backend:
      #
      #   * the shell emits ZERO entropy records of its own -- `bash -c 'echo
      #     hello'` produces none on either platform, MSYS bash under
      #     `msys-2.0.dll` included;
      #   * `$RANDOM` emits ZERO records, so a script whose whole output is
      #     `echo $RANDOM > out.txt` is unreproducible and leaves no entropy
      #     evidence at all -- the signal is NOT what guards against
      #     script-level non-determinism;
      #   * every record a gate action does emit comes from a CHILD the
      #     script chose to run. Across CodeTracer's ten gates: 45 records,
      #     all `getrandom`, all from `mktemp` (23) and `git` (22) by their
      #     own pids.
      #
      # So a blessing here would waive nothing about the shell and everything
      # about strangers. The engine's policy is ACTION-scoped while the
      # evidence is PROCESS-TREE-scoped; for a compiler the two coincide (the
      # tree under `nim` is nim, gcc and ld), for an interpreter the tree is
      # chosen by the SCRIPT. And the waiver is not theoretical: a `mktemp`
      # record and a `uuidgen > out.txt` record differ in no field but the
      # emitting pid, so blessing the benign one publishes a cache entry for
      # a product that is different on every run.
      #
      # The right mechanism is to bless the tool that emitted -- `mktemp`,
      # `git` -- in its own CLI spec, and THAT MECHANISM NOW EXISTS: the
      # engine keeps `MonitorRecord.osPid` on an `EntropyObservation`,
      # resolves it against the capture's own `mrProcessExec` records, and
      # asks `repro_core/entropy_blessings.EntropyBlessedTools` about the
      # resolved image. `packages/mktemp.nim` and `packages/git.nim` carry
      # those declarations. A gate whose every entropy record belongs to a
      # blessed tool now publishes; one that also runs `uuidgen` still does
      # not, and that pair is the whole point.
      #
      # NONE OF WHICH CHANGES THIS FILE'S ANSWER. The per-image waiver is a
      # claim about ONE TOOL's randomness, made by somebody who can make it.
      # A blessing here would still be a claim about every program a script
      # chooses to run, made by somebody who cannot -- and it is now not even
      # needed for the case it was asked for.
      #
      # Guarded by `tests/t_shell_entropy_is_not_blessed.nim`, which asserts
      # BOTH wrappers separately because a blessing reaches them by
      # different routes and one assertion would leave the other open.

      call:
        flag command is string,
          alias = "-c",
          required = true
        pos args is seq[string],
          position = 0,
          required = false

const ShellHostSystemEnv*: seq[(string, string)] =
  when defined(windows): @[("MSYSTEM", "MINGW64")]
  else: @[]
  ## The environment the Windows `sh` needs to report a MinGW host. It is
  ## declared ON THE ACTION at the stdlib's shell launch points: `shell()`
  ## below, and `autotools_package`'s configure, make and install. Being a
  ## declared variable, it enters the action's key by value.
  ##
  ## WHY. The arms above used to name Git's `bin/sh.exe` launcher, which set
  ## `MSYSTEM=MINGW64` along with the PATH rewrite the arms now avoid. The
  ## MSYS runtime reads it for `uname -s`: `MINGW64_NT-...` with it,
  ## `MSYS_NT-...` without. `config.guess` keys on that, so an autotools
  ## build without an explicit `--host` (pcre2) would configure for
  ## `x86_64-pc-msys` instead of `x86_64-w64-mingw32`.
  ##
  ## WHY HERE AND NOT ON THE ARM. An arm's `env =` reaches only the
  ## home-profile realizer, so it would never reach a build action, and it
  ## would set `MSYSTEM` in the user's global environment. No channel yet
  ## lets a realization state the environment its executable needs in the
  ## actions that use it (reprobuild-pm issues/
  ## 2026-11-11-a-tool-realization-cannot-declare-the-environment-its-executable-needs.md).
  ##
  ## THE GAP. An edge that runs `inlineExecCall(["sh", "-c", ...])` itself
  ## gets an MSYS host: `node_package`, `cmake_package`, `meson_package` and
  ## the other constructors that do so, and any recipe that does. Nothing in
  ## them depends on the host triplet today. So is the generated
  ## `sh(command = ...)` wrapper, which has no environment slot. A path-mode
  ## `sh` (MSYS2's, from PATH) reports MSYS whatever is declared here.

proc withShellHostSystemEnv*(env: openArray[(string, string)]):
    seq[(string, string)] =
  ## ``env`` plus ``ShellHostSystemEnv``. A name ``env`` already declares
  ## keeps the caller's value.
  result = @env
  for (name, value) in ShellHostSystemEnv:
    var declared = false
    for entry in env:
      if entry[0] == name:
        declared = true
        break
    if not declared:
      result.add((name, value))

proc shell*(command: string; args: seq[string] = @[]; actionId = "";
            deps: openArray[string] = [];
            after: openArray[BuildActionDef] = [];
            extraInputs: openArray[string] = [];
            extraOutputs: openArray[string] = [];
            ignoredInputPrefixes: openArray[string] = [];
            depfile = ""; cacheable = true;
            actionCachePolicy = defaultActionCachePolicy();
            commandStatsId = "";
            extraEnv: openArray[(string, string)] = [];
            dependencyPolicy = automaticMonitorPolicy(
              captureBreadth = mcbFullCapture);
            stateDependentPeak = false;
            networkEscapeHatch = "";
            pool = "";
            poolUnits = 1'u32): BuildActionDef
    {.discardable.} =
  ## ``pool`` / ``poolUnits``: the named pool this edge joins and the units
  ## it holds while it runs, exactly as on ``buildAction`` and the typed
  ## edges (``NimUnittestBinary(...).run(pool = ...)``). A shell line is an
  ## executable action like any other, so it carries its pool membership in
  ## its resource request: RunQuota admits it against the pool's capacity,
  ## and on the bypass path the engine's local pool gate does. This is how a recipe
  ## serialises a test it can only write as a shell line (a ``node`` suite,
  ## a browser run behind ``just``, a nested ``repro build``) with its typed
  ## test runs: declare ``buildPool("<name>", 1)`` and pass
  ## ``pool = "<name>"`` to both. An empty ``pool`` joins none.
  ##
  ## ``networkEscapeHatch``: a non-empty justification lets the script
  ## reach the network, which run-time ``netDenied`` enforcement otherwise
  ## refuses (a script that drives the Nix daemon over its unix socket is
  ## the usual case). It is the same declaration as
  ## ``buildAction(networkEscapeHatch = ...)``: keyed, shown by
  ## ``repro graph --json`` and reported on every build. Prefer removing
  ## the dependency; a fetch belongs on a pinned fetch edge.
  ##
  ## ``stateDependentPeak``: the script runs a tool that keeps state between
  ## runs which decides how much work a run does -- ``cargo build`` with a
  ## kept target directory, an incremental compiler with its cache -- so a
  ## run that found nothing to do says nothing about the next run's memory.
  ## The edge then asks RunQuota never to cap it from the command's history
  ## (``BuildActionDef.stateDependentPeak``); it is capped as a command with
  ## no recorded maximum is, by the memory free when it starts. A shell
  ## line cannot say what it runs, so only the recipe can set this.
  ##
  ## ``extraEnv`` declares environment variables ON THIS ACTION. Two
  ## consequences, and the second is the one worth reaching for:
  ##
  ##   * the value is LAYERED OVER the inherited environment, and a
  ##     declared name REPLACES the inherited one — so the action stops
  ##     reading whatever the caller happened to export;
  ##   * the (name, value) pair is mixed into the action's weak
  ##     fingerprint by ``keyedOnActionEnvironment``, so two builds that
  ##     differ only in a declared value get different cache keys.
  ##
  ## That pairing is the whole point. An environment variable a script
  ## READS but the action does not DECLARE still reaches the script (the
  ## launcher inherits), yet contributes nothing to the key — so the
  ## engine may serve a result computed under a different value of it.
  ## Declaring it closes both halves at once.
  ##
  ## Values must be a function of the RECIPE, not of the host: the
  ## provider snapshot and the lowered-graph cache are both reused across
  ## invocations that differ only in the ambient environment, so a value
  ## read here with ``getEnv`` would be snapshotted at the first build and
  ## served to every later one. Where a build must be switchable, declare
  ## the two settings as two actions (or route the choice through a
  ## variant, which IS folded into the lowered-graph cache key).
  ##
  ## ``dependencyPolicy`` selects how the engine gathers this shell
  ## action's dependency evidence. It defaults to
  ## ``automaticMonitorPolicy()`` — automatic monitoring is the spec
  ## baseline for opaque tools (Reprobuild-Development.milestones.org
  ## M17). Recipes wrapping a toolchain that emits its own recognized
  ## dependency reports (e.g. a ``bash -c '... cargo build ...'``
  ## indirection where cargo writes ``.d`` depfiles) should pass an
  ## explicit ``makeDepfilePolicy(...)`` / recognized-report policy so
  ## the engine still collects real evidence. There is intentionally NO
  ## declared-only opt-out: a "track only declared inputs, mark complete
  ## anyway" policy is a soundness hole and was removed (M17). An action
  ## that genuinely cannot be monitored and has no other evidence must be
  ## made non-cacheable (``cacheable = false``) per
  ## Monitor-Hook-Shim.md:501, never marked complete-on-declared-inputs.
  ##
  ## ``ignoredInputPrefixes`` is merged into the supplied policy so
  ## callers can keep using the convenience parameter without having
  ## to build the policy object themselves; an explicit
  ## ``ignoredInputPrefixes`` on the policy is preserved and the two
  ## sets are unioned.
  ##
  ## DA-6 -- THE DEFAULT ``dependencyPolicy`` SPELLS THE CAPTURE-BREADTH
  ## DECLARATION EXPLICITLY, as ``captureBreadth = mcbFullCapture``, even though
  ## that is the field's zero value and omitting it would compile to the same
  ## bytes. It is written for the reason the paragraph below is written: this
  ## proc is the ONLY place a shell edge's declaration can be made, because the
  ## ``cli:`` block above reaches only the GENERATED ``sh(...)`` wrapper, and a
  ## default that happens to be right is indistinguishable from a default nobody
  ## considered. The argument -- ``sh`` guarantees nothing about what runs under
  ## it, so it can vouch for no category, and a ``nix build`` edge arrives here
  ## rather than at ``packages/nix.nim`` -- is written out at that ``cli:``
  ## block; read it before narrowing this.
  ##
  ## A CALLER MAY STILL PASS ITS OWN POLICY, and that is not a hole in the
  ## declaration: a recipe passing ``makeDepfilePolicy(...)`` for a
  ## ``bash -c '... cargo build ...'`` indirection is choosing a different
  ## EVIDENCE SOURCE, not narrowing this one, and whatever breadth it carries is
  ## still checked against ``ReprobuildConsumedInterest`` at compile time in the
  ## engine. The vocabulary has no word for a declaration that drops evidence a
  ## consumer reads.
  ##
  ## THIS PROC IS THE ONLY PLACE A SHELL EDGE COULD BE ENTROPY-BLESSED, and
  ## it deliberately is not: the `recordToolInvocation` call below passes no
  ## `nonDeterminism`, so every shell edge is `ndpUnblessed`. The `cli:`
  ## block above cannot do it from here -- a blessing there reaches only the
  ## GENERATED wrapper. The argument for leaving it unblessed, and the
  ## io-mon measurement it rests on, is written out at that `cli:` block;
  ## read it before adding the argument here.
  var resolvedPolicy = dependencyPolicy
  for prefix in ignoredInputPrefixes:
    if prefix.len > 0 and prefix notin resolvedPolicy.ignoredInputPrefixes:
      resolvedPolicy.ignoredInputPrefixes.add(prefix)
  let call = publicCliCall("sh", "sh", "", "sh.sh.call", @[
    cliArg("command", command, cpkFlag, 0, "-c"),
    cliArgSeq("args", args, cpkPositional, 0)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultToolActionId(call)
  result = recordToolInvocation(selectedActionId, call,
    deps = combineActionDeps(deps, after),
    extraInputs = extraInputs,
    extraOutputs = extraOutputs,
    pool = pool,
    poolUnits = poolUnits,
    depfile = depfile,
    cacheable = cacheable,
    commandStatsId = commandStatsId,
    dependencyPolicy = resolvedPolicy,
    actionCachePolicy = actionCachePolicy,
    extraEnv = withShellHostSystemEnv(extraEnv))
  # THE EDGE DECLARES THE TOOLS ITS PACKAGE NAMES. A shell command line
  # can run anything, so unlike a typed tool call (`nim.c` names `nim` and
  # its C compiler) it cannot say what it runs; the package's `uses:` /
  # `nativeBuildDeps:` lists already do. Without this the edge declared
  # nothing, inherited the caller's `PATH` behind `sh`'s own directory, and
  # ran the HOST's `make` / `gcc` under `--tool-provisioning=nix` while
  # reporting success. Spec:
  # Hermetic-Builds-And-Path-Independence.md §"Shell edges declare their
  # package's tools".
  #
  # They are recorded APART from the edge's own refs, in
  # `packageToolIdentityRefs`, and the CLI merges them in when it lowers the
  # edge -- minus every selector that is a cross-repo producer, which is
  # admitted only by an edge that names it (Cross-Repo-Source-Consumption.md
  # §4.2b.3). Only the CLI knows which selectors those are. Once merged they
  # are ordinary refs: they select the tools for realization and give the
  # edge the hermetic `PATH` (`actionPathDecision`).
  #
  # The list is a function of the package declaration alone, never of which
  # other edges a build selects, so the edge's `PATH` and key are the same
  # under `repro build .` and `repro build <this-target>`.
  let packageName = activeShellPackageName()
  if packageName.len > 0:
    let refs = packageShellToolRefs(packageName)
    var kinds: seq[ToolIdentityRefKind] = @[]
    for _ in refs.native:
      kinds.add(tirkNative)
    for _ in refs.build:
      kinds.add(tirkBuild)
    let declared = refs.native & refs.build
    if declared.len > 0:
      setRegisteredActionPackageToolIdentityRefs(result.id, declared, kinds)
      # The returned value is a copy of the registry row; keep it in step
      # so a caller that inspects it sees what the engine will see.
      result.packageToolIdentityRefs = declared
      result.packageToolIdentityRefKinds = kinds
  if stateDependentPeak:
    result = withStateDependentPeak(result)
  if networkEscapeHatch.len > 0:
    result = withNetworkEscapeHatch(result, networkEscapeHatch)
