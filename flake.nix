{
  description = "Reprobuild development environment";

  inputs = {
    # Keep the shipped SIP replacements available when a child has an empty PATH.
    stackable-hooks-macos-tools = {
      url = "github:metacraft-labs/stackable-hooks-macos-tools/1ad378d58776ec9b6cc73e1c27b8e53c15676f03";
    };
    nixos-modules.url = "github:metacraft-labs/devops-modules";
    # This module input supplies the toolchain, not another Repro release.
    # Follow this flake itself so consumers retain one Reprobuild pin while
    # the module and Nixpkgs revisions remain independently pinned.
    nixos-modules.inputs.reprobuild.follows = "";
    # microvm.nix, reached through this module input, locks `spectrum` from
    # spectrum-os.org, which stopped answering. devops-modules drops it in its
    # own `microvm` (`spectrum.follows = ""`), and this lock inherits that as
    # `spectrum: ["nixos-modules"]`, so no override is declared here. Do not
    # restate it as `nixos-modules.inputs.microvm.inputs.spectrum.follows`:
    # the stdlib's Nix (2.28.5) cannot evaluate an override two inputs deep,
    # and consumers evaluate this flake with it
    # (scripts/check_flake_evaluates_with_oldest_nix.sh).
    nixpkgs.follows = "nixos-modules/nixpkgs-unstable";
    flake-parts.follows = "nixos-modules/flake-parts";
    git-hooks.follows = "nixos-modules/git-hooks-nix";
    # `bundlers` is the official NixOS bundler collection (the same set
    # `nix bundle --bundler github:NixOS/bundlers#toArx` reaches for). We
    # consume only the nix-community/nix-bundle source it locks
    # (`bundlers.inputs.nix-bundle`), whose arx and nix-user-chroot pieces
    # package the full `reprobuild` store closure into ONE self-extracting,
    # relocatable executable (see `packages.repro-portable` below and
    # nix/repro-portable/package.nix). Follow our nixpkgs so those helper
    # tools share the fleet's package set rather than pulling a second one.
    bundlers = {
      url = "github:NixOS/bundlers";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    runquota-src = {
      # The shared per-user POSIX daemon and its clients require RunQuota's
      # explicit private endpoint policy, ``--idle-exit-after`` and the
      # lifetime lock, currently published on ``agents``. Keep standalone
      # builds on that API too: a newer sibling must not mask an older
      # packaged daemon that ignores RUNQUOTA_ENDPOINT_SCOPE or refuses
      # ``--idle-exit-after``.
      url = "github:metacraft-labs/runquota/agents";
      # A FLAKE INPUT, NOT A BARE SOURCE TREE. Both uses are served by the one
      # pin: ``${runquota-src}`` still coerces to the fetched source root (so
      # ``RUNQUOTA_SRC`` and every ``--path:`` into ``libs/*/src`` are
      # unchanged), and ``runquota-src.packages.<system>.default`` gives us the
      # daemon+CLI built by runquota's OWN package derivation instead of a copy
      # of it maintained here.
      #
      # Why that matters: runquota's ``runquotad`` / ``runquota`` binaries have
      # their own dependency closure, and it grows. M13b's published aggregate
      # table made ``runquota_daemon`` and ``runquota_cli_support`` import
      # ``shm_lease/*``, which runquota's package derivation feeds itself from
      # its own ``nim-shm-lease`` input. A mirrored derivation here would have
      # to re-learn that input — and the next one — even though reprobuild
      # imports none of those modules; it compiles only
      # ``runquota_client``/``_codec``/``_core``/``_ipc``/``_process``/``_protocol``
      # from the source tree, and none of them reach ``shm_lease``.
      # Delegating the build keeps runquota's transitive dependencies
      # runquota's business.
      #
      # ``nixos-modules`` follows ours so runquota's package set is this
      # flake's package set — one nixpkgs evaluation, not two.
      inputs.nixos-modules.follows = "nixos-modules";
      # runquota reads the organisation's tool pins (among them the
      # reprobuild revision its release packaging compiles against) from
      # ``metacraft-github-actions``. Follow this flake's copy, so the closure
      # has one pin set rather than a second, competing one.
      inputs.metacraft-github-actions.follows = "metacraft-github-actions";
    };
    io-mon-src = {
      # io-mon ships the ``io_mon`` Nim package (the byte-identical wire-format
      # + ABI relocation of the former repro_monitor_depfile / shim / hooks
      # stack). The build engine, CLI io-monitor driver and monitor tests import
      # it; config.nims reads IO_MON_SRC (then falls back to a ``../io-mon``
      # sibling). Like the other source inputs, the sandboxed package build and
      # the override-free CI jobs have no sibling, so seed it from this input.
      #
      # Pinned to the hardened io-mon revision validated for this retirement
      # campaign.
      #
      # Bumped to the Lossless-Event-Capture dev tip: io-mon's Linux dependency
      # channel is now the grow-only shared-memory set ``nim-shm-gset`` (Candidate
      # C — dedup-at-source, no orphan spill). fs_snoop.nim / writer.nim now
      # ``import shm_gset`` + ``shm_gset/transport``, so this pin requires the
      # nim-shm-gset-src input below and its SHM_GSET_SRC wiring.
      #
      # In-Process-Monitor-Hosting HM-4 — bumped to the IoMon-Decomposed-Host-API
      # DH-4 tip. The engine hosts io-mon's consumer IN-PROCESS now, and the
      # decomposed lifecycle it calls (``startMonitor`` / ``pollMonitor`` /
      # ``finishMonitor``, plus ``FsSnoopRequest.env`` / ``.cwd``) does not exist
      # at all in the previous pin: at ``3a7c15cd`` ``fs_snoop`` exports only
      # ``findShimLibrary`` / ``completeness`` / ``records`` / ``runMonitored`` /
      # ``runFsSnoopCli``, and ``FsSnoopRequest`` has neither ``env`` nor ``cwd``.
      # THIS PIN IS THE PREREQUISITE, not a refresh — io-mon's source having the
      # API is not the same thing as reprobuild's BUILD having it. Note that a
      # developer shell entered through ``.envrc`` sets NIX_FLAKE_OVERRIDE_AUTO=1
      # and therefore resolves ``IO_MON_SRC`` from a ``../io-mon`` sibling when one
      # exists; this pin is what the sandboxed package build and the override-free
      # CI jobs use, and it is the revision the two must agree on.
      #
      # Bumped again to the sweep-cost fix: ``finishMonitor``'s §4.1 descendant
      # sweep no longer walks all of /proc per call (~105 ms → ~6 ms), which is
      # what makes in-process hosting a throughput WIN rather than a regression,
      # and the same commit closes a false-complete hole in which an ``opendir`` /
      # ``readdir`` fault during the sweep was silently reported as "no
      # descendants" instead of as an incomplete observation.
      #
      # Bumped to the depfile-format rename tip, which also includes the
      # memory-frugal ``streamMonitorDepFileRecords`` API consumed directly by
      # repro_build_engine. Keeping the sandbox pin behind that API makes the
      # release build fail even when a newer sibling checkout masks the skew.
      #
      # Bumped to the per-request event-interest API used by the engine to avoid
      # collecting categories an edge does not depend on. The enum, request
      # field, and environment codec are all introduced by this revision.
      #
      # Workspace locks pin sibling checkouts. This declaration and flake.lock
      # pin the standalone Nix input, which must also parse the CLI's --interest
      # flag when no sibling checkout overrides it.
      #
      # Bumped to the revision that stops the Linux shim referencing
      # nim-stackable-hooks' amd64-only raw-syscall substrate. This input is
      # what `librepro_monitor_shim.so` is actually compiled from (the sandboxed
      # package build and CI have no io-mon sibling), so the previous pin
      # produced a shim with five undefined `stackable_linux_*` symbols on
      # aarch64. LD_PRELOAD binds eagerly, so every `eph-linux-arm64` lane in
      # the fleet died on the first monitored process with
      # `undefined symbol: stackable_linux_chain_sigtrap` — surfacing as
      # `repro build: error: interface extraction edge asFailed`.
      # The engine also uses EvidenceScope and the scoped depfile format.
      #
      # Bumped to 3ec0223, which is the revision this repo's flake.lock already
      # builds. The two had silently diverged: a `repro flake refresh-lock` run
      # moved `locked.rev` here without touching this url, and nix reuses a lock
      # entry on its ORIGINAL ref alone — it never compares `locked` against
      # `original` — so the pin below read as ac3e5b97 while every build fetched
      # 3ec0223, with no warning. The engine now declines to move a pin stated
      # here, so this class of divergence cannot recur; this line repairs the
      # instance that already existed.
      #
      # Everything the paragraphs above justify still holds: ac3e5b97 is an
      # ANCESTOR of 3ec0223, so the aarch64 `stackable_linux_*` fix, the
      # event-interest API and the scoped depfile format are all carried
      # forward. 3ec0223 is published on `dev` and is the revision the workspace
      # has actually been building and testing against.
      #
      # Bumped to 1c41ba8: `ci: name the shared modules repo by the name it has
      # now`. ONE commit, and it changes no source at all — it retargets
      # io-mon's own `nixos-modules` input from `metacraft-labs/nixos-modules`
      # to `metacraft-labs/devops-modules`, the repo's current name, which is
      # the url THIS flake already uses for that input. So the bump carries no
      # behaviour with it; it makes the sibling and the pin agree again (they
      # had drifted by exactly this commit) and makes io-mon name the shared
      # modules repo the way the rest of the workspace does. 1c41ba8 is the tip
      # of io-mon's `dev`.
      #
      # Bumped to b5c7990: `shim: build with -d:useMalloc, because the shim does
      # not own its threads`. This input is what `librepro_monitor_shim.*` is
      # compiled from in the sandboxed package build and in CI, and the
      # previous pin builds a shim whose Nim allocator owns one heap PER THREAD.
      # Injected into a host whose threads exit on the host's schedule, a cell
      # freed on a thread other than its allocator's is handed back through a
      # pointer into a TLS block the loader has already discarded. Measured on
      # Windows as a 0xC0000005 in `addToSharedFreeList` on .NET's finalizer
      # thread in every `powershell.exe` that hosted a large `nim c` -- the
      # wrapper reprobuild itself uses for a compiler argv longer than cmd.exe
      # accepts -- which surfaced for days as `__repro_provider_compile
      # asFailed` blamed on the compiler. The pin carries the fix into every
      # build that has no io-mon sibling; the sibling-overridden developer
      # shells already have it. b5c7990 is the tip of io-mon's `dev`.
      # Keep shim allocations out of rustc's replacement allocator: its clock
      # reads can run under the allocator lock. b72fb8d preserves time evidence
      # while fixing native flake activation of rustc-based environments.
      # 0c312f2 also drops unused glibc companion libraries from the shim.
      # Bumped to a3edfab (io-mon#34): the Windows shim no longer installs a
      # Nim signal handler in the processes it is injected into, and a spawn
      # whose child had to be terminated during injection now fails cleanly.
      # Requires nim-stackable-hooks 72f5782 (below).
      # Bumped to 279a17b, io-mon's `dev` tip. `src/` is BYTE-IDENTICAL to
      # a3edfab (`git diff a3edfab origin/dev -- src/` is empty), so this
      # changes no compiled byte; it moves the pin off a mid-history commit and
      # onto the revision the rest of the workspace builds against, which is
      # what keeps the four channels that name io-mon from drifting apart again.
      # Bumped to 07cc4af (io-mon#39), io-mon's `dev` tip. This one DOES change
      # compiled bytes, and it is the first bump since 279a17b that does:
      # `git diff 279a17b 07cc4af -- src/` was empty for every intervening
      # revision, and io-mon#39 is the first `src/` change since the pin. It
      # gives the `.iomon-frag` merge path the observation-identity fold, which
      # macOS and Windows captures never had. Leaving the pin behind would build
      # a merge path WITHOUT the fold while io-mon's capability declaration --
      # which this same revision moves into the supported set -- says the fold
      # is there, i.e. an over-claim in the depfile this engine reads.
      # Preserve child exec identities and the resumed parent guard across vfork.
      # Bumped to 31b05a5 (io-mon#41): IPC connect records carry the socket
      # path and the peer uid (endpoint-keyed daemon trust), and
      # `FsSnoopRequest.isolateEnv` launches a child from its declared
      # environment alone (Dev-Env-Warm-Entry.md).
      # Keep this, the lock, sibling clone and package fallback on one revision.
        # Bumped to e750199 (2026-09-30), io-mon's `agents` tip: it contains
        # 53994c0 (dev's observation-identity fold + agents' vfork repairs) and
        # 31b05a5 (io-mon#41: endpoint + peer-uid IPC records, isolated launch).
        # Bumped to b464ce1 (2026-10-03), io-mon's `agents` tip; e750199 is an
        # ancestor.
        # Bumped to 0b0476a (2026-10-11), io-mon's `agents` tip; 1053102 is an
        # ancestor and `git diff 1053102 0b0476a -- src/` is empty.
        # Bumped to ca28cce (2026-10-13), io-mon's `agents` tip; 0b0476a is an
        # ancestor. 142f658 carries capture controls into explicit Linux child
        # environments and hands nested Linux evidence back to the parent; the
        # macOS and Windows capture paths are unchanged.
        # Bumped to f72ee0e (2026-10-14), io-mon's `agents` tip; ca28cce is an
        # ancestor. 41c114f resolves connect forwarding before application
        # constructors and b364626 keeps capture complete across cooperating
        # shim images, both in the Linux preload runtime. `fs_snoop` now keeps
        # a nested child's public evidence scope and carries the enclosing
        # run's full collection in a separate, host-owned variable.
        # Bumped to 295a2e5 (2026-10-14), io-mon's `agents` tip; f72ee0e is an
        # ancestor. The batched fragment writer checks the descriptor's
        # identity where it touches the descriptor instead of once per record,
        # and the Linux close hook lets a tracee's close of a replaced
        # descriptor number reach the kernel.
        # Bumped to 51228b5 (2026-10-15), io-mon's `agents` tip; 6e7d2cf is an
        # ancestor. 51228b5 lets small-stack threads start and run under the
        # Linux shim; the macOS and Windows capture paths are unchanged.
        # Bumped to 6453936 (2026-10-15), io-mon's `agents` tip; 51228b5 is an
        # ancestor. Under full action monitoring Node 24 started (51228b5) but
        # Chromium 143 headless still hung: recording a call the host made
        # under its allocator lock allocated from that same allocator.
        # cb1db14 moved the shim's private heap to glibc's allocator, which
        # broke every nixpkgs gcc-wrapper (bash 5.2's bundled sbrk malloc and
        # glibc's main arena both moved the program break, and the exec hooks
        # handed bash an `environ` from the shim's heap), so it is not pinned
        # on its own. 6453936 gives the shim its own mmap-backed allocator that
        # touches neither the break nor `environ`, makes execvp search PATH only
        # (never `./name`), and keeps raw-clone children of multi-threaded
        # hosts off shim locks. cb1db14 also adds the probe/enumeration entry
        # points Node and Chromium call and per-architecture raw-syscall
        # numbers.
        # Bumped to 9576b79 (2026-10-15), io-mon's `agents` tip; 6453936 is an
        # ancestor. On macOS, re-propagates capture seed variables across
        # clean-env spawns, keeps only the last co-loaded shim image active
        # while routing internal forwarders and raw syscalls past sibling shim
        # wrappers, and reads `syscall(2)` variadic arguments from the stack per
        # the arm64 Apple Darwin ABI.
        # Bumped to 3ccdd4b (2026-10-15), io-mon's `agents` tip; 9576b79 is an
        # ancestor. On Linux, children of an inline `syscall` clone and of
        # glibc's clone(3) reclaim inherited shim locks; a vfork child's
        # successful exec no longer leaks the prepared environment into the
        # parent; and realpath, canonicalize_file_name and the readlink family
        # record every symbolic link they follow and the path they end at.
        # Bumped to 414a3de (2026-10-15), io-mon's `agents` tip; 3ccdd4b is an
        # ancestor. On Linux, that replay also records each directory it walks
        # through, the first absent component, and the link the readlink
        # family reads with its target, so a directory replaced by a link and
        # a retargeted link change a recorded input.
        # Bumped to 527368e (2026-10-16), io-mon's `agents` tip; 414a3de is an
        # ancestor. Test-only: the macOS nesting fixtures give their second
        # shim its own install name, so they run two distinct shim images.
        # Bumped to 2801e94 (2026-10-16), io-mon's `agents` tip; 527368e is an
        # ancestor. Linux records path mutations, the directories glob(3)
        # scans, and the files and directories mkstemp and mkdtemp create;
        # the writer closes a byte-capped fragment once on a key change.
        # Trapped inline syscalls are classified from what they named when
        # they trapped; the engine folds the new records (`monitorRemovals`).
        # Bumped to a4378d9 (2026-10-16), io-mon's `agents` tip; 2801e94 is an
        # ancestor. Trapped inline syscalls that cannot be classified before
        # the image ends (an exit or exec from inside a hook, a fork child
        # before exec, a thread trapping after the exit drain) are reported as
        # event-loss instead of vanishing; execveat and fexecve run the exec
        # hook, so their child is monitored and the exec is recorded.
        # Bumped to f33311e (2026-10-16), io-mon's `agents` tip; a4378d9 is an
        # ancestor. A fork child of a multi-threaded process records what it
        # reads before exec when no shim lock was held at the fork; otherwise
        # (and after a raw clone or _Fork) it reports the evidence it skips
        # as event-loss instead of grading complete without it.
        # Bumped to 3f8788c (2026-10-17), io-mon's `agents` tip; f33311e is an
        # ancestor. Each directory a glob(3) scan opens is recorded with the
        # pattern component matched there, when it can be named with
        # certainty, so the engine keys the scan on the matching entries.
      # macOS and Windows now fail incomplete when descendant quiescence
      # cannot be established; keep the host and its capture tests in sync.
      # Bumped to 091fa26 (2026-10-18), io-mon's `agents` tip; 45773f6 is an
      # ancestor. The macOS shim records a relative path anchored on the
      # directory it resolved against when the call was made, so a tool that
      # chdir()s (`git -C <repo>`) is no longer keyed on phantom paths under
      # the action's cwd.
      # Bumped to 71b4d7c (2026-10-21), io-mon's `agents` tip; 091fa26 is an
      # ancestor. The Linux shim records a directory enumeration anchored on
      # the cwd at the time of the opendir, so `git -C <repo>` is no longer
      # keyed on phantom enumerated directories under the action's cwd.
      # Bumped to 8a9a71c (2026-10-21), io-mon's `agents` tip; 71b4d7c is an
      # ancestor. The Linux shim keeps a `..` that follows a symlink as
      # spelled instead of folding it lexically, so `link/../x` is recorded
      # beside the link's target, where the kernel resolved it.
      # Bumped to 4d468bc (2026-10-21), io-mon's `agents` tip; 8a9a71c is an
      # ancestor. Windows proves tree quiescence with a Job Object, so a
      # healthy Windows capture is complete again; it needs the job
      # assignment in nim-stackable-hooks 6082ee94 (below).
      # Bumped to 06ee30a (2026-10-22), io-mon's `agents` tip; 4d468bc is an
      # ancestor. Entering an image the Linux shim cannot be loaded into (a
      # 32-bit, static or static-pie program, or a script run by one) is now
      # an event-loss, so such a capture no longer publishes. It brings
      # io-mon's nim-stackable-hooks 059c549 requirement (below).
      # Bumped to 6fc4ba9 (2026-10-22), io-mon's `agents` tip; 06ee30a is an
      # ancestor. Execute-only images, a posix_spawn whose file actions change
      # the child's directory, and an exec from a thread that cannot record
      # are now graded as loss too.
      # Capture raw renameat2 through syscall() and trapped inline sites,
      # including both exchange paths, instead of reporting unknown loss.
      # Bumped to b4679706 (2026-10-30), io-mon's `agents` tip; 6fccd929 is an
      # ancestor. The Linux shim now builds and runs on 32-bit ARM (armhf):
      # the ILP32 large-file and 64-bit-time entry points of a 32-bit glibc
      # are interposed separately, which is what `scripts/cross/
      # build_linux_cross.sh` ships to an armhf add-on host. LP64 builds are
      # unchanged.
      # Bumped b4679706 -> e0fe6b44 (2026-10-30, io-mon `agents`): the shim's inline
      # raw-syscall trap and syscall(2) owner protocol are compiled on 32-bit ARM too,
      # on nim-stackable-hooks' ARM EABI substrate (below), and the classifier knows
      # ARM's stat64/lstat64/fstat64/fstatat64/mmap2. An armhf capture now grades
      # mcComplete where it graded mcIncomplete on two unsupported-architecture
      # losses (rpi2). io-mon's own pins of nim-shm-gset/-queue move to the
      # preallocating revisions below.
      # Bumped e0fe6b44 -> 7a3e4c89 (2026-10-30, review fixes): a Thumb-capable
      # image the ARM scanner cannot cover is recorded as a loss (mcIncomplete)
      # instead of graded complete; 32-bit ARM links libatomic; the trap
      # handler's non-site fallback notes the signal.
      # Bumped 7a3e4c89 -> e05beda0 (2026-10-30, re-review blocker): the shim's
      # inline patch-status global is POD again and keeps its static C
      # initializer; at 7a3e4c89 Nim re-initialised it after the shim's
      # constructor, so no late scan ever ran and every dlopen graded the
      # capture mcIncomplete on both armhf and x86-64.
      # Bumped e05beda0 -> e66e05c9 (2026-11-05, io-mon `agents`): brings 3d47bb1
      # (G42), the macOS tree-lifetime guard. Until it, io-mon graded every macOS
      # capture incomplete ("no complete tree-lifetime guard"), so the engine
      # never published a monitored edge on macOS. A capture is now complete
      # when no recorded or marked descendant survives the root; one that does
      # survive is still a loss.
      # Bumped e66e05c9 -> ac06360d (2026-11-08, io-mon `agents`): brings 23556a3,
      # the exported dlsym answers dlsym(RTLD_NEXT) relative to its caller. Before it,
      # an LD_PRELOAD hook library loaded after the monitor shim (an agent session's
      # command-trace shim) got its own export back as the "next" definition and
      # recursed until it crashed, so every monitored action failed silently.
      # Bumped ac06360d -> 7a9b2f33 (2026-11-11, io-mon `agents`): brings fe50a98,
      # which classifies raw write/pwrite64/writev/pwritev syscalls, and 7a9b2f3,
      # which answers dlsym(RTLD_DEFAULT) relative to the caller too. A hook library
      # preloaded beside the monitor shim that writes through syscall(SYS_write)
      # (an agent session's command-trace shim) made every monitored root report
      # `libc raw syscall unsupported nr=1`, so the engine withheld every record
      # (reprobuild-pm issue 2026-11-01-monitored-root-reports-no-process-start).
      # Guarded by tests/e2e/io-monitor/
      # t_inherited_preload_hook_library_keeps_root_monitored.nim. Needs
      # nim-shm-gset 7bc81ad (below) for `emitNoGrow`.
      # Bumped 7a9b2f33 -> 8fd53d43 (2026-11-12, io-mon `agents`): brings 8fd53d4,
      # the macOS shim's fork-child lock fix, and c9f87d7 on the way. A fork child
      # of a multi-threaded process inherited a shim lock another thread held at
      # the fork and waited on it forever in its first close or dup2 (hung cargo
      # and go build children under repro build on macOS; reprobuild-pm issue
      # 2026-11-12-io-mon-macos-shim-deadlocks-a-fork-child-on-its-own-fd-lock).
      # Such a child now skips the shim's tables until exec and reports the skip
      # as event-loss.
      # Bumped 8fd53d43 -> 35829647 (2026-11-12, io-mon `agents`): the preload
      # runtime's trap handler reaches the shim's signal-death flush through a
      # weak reference again. c8bc874 made it a strong one, so a hook library
      # built on the runtime without the shim failed to load ("undefined symbol:
      # repro_linux_sig_safe_flush_at_signal_death") and
      # t_stackable_hooks_extracted_process_tree's extracted runtime exited 127.
      # Bumped 35829647 -> a7b272f6 (2026-11-14, io-mon `agents`): the Linux
      # shim builder removes the dev shell's linker-wrapper rpaths from its link
      # (stdenv's `-rpath $out/lib` in NIX_LDFLAGS named a directory that never
      # exists) and refuses to publish a shim carrying any DT_RUNPATH, which
      # stopped programs that find their C runtime through their own DT_RPATH
      # from loading the shim. 58048ea gives macOS Apple toolchain drop-ins the
      # shim's default SDK.
      # Bumped a7b272f6 -> 4212d138 (2026-11-14, io-mon `agents`): the Linux
      # shim excludes its own image from inline-syscall patching by the address
      # of its trap handler, not by its file name, so a copy of the shim under
      # another name (a `REPRO_MONITOR_SHIM_LIB` override) no longer patches
      # its own raw syscalls and kills every program with SIGTRAP. 77bf297f
      # runs an inline clone with a child stack outside the trap handler.
      # Bumped 4212d138 -> 30d85793 (2026-11-15, io-mon `agents`): on macOS a
      # monitored root whose own command is a SIP-protected binary (an action
      # spelled `/bin/sh -c ...`) is spawned through its non-SIP drop-in, so
      # its tree is captured instead of lost and the result can be published.
      # The range also carries Linux fixes (wordexp/pidfd_spawn process starts,
      # an uninjectable /bin/sh under system/popen reported as a loss, a
      # refusal to build the shim against a non-glibc libc).
      # Bumped 30d85793 -> 73572696 (2026-11-16, io-mon `agents`): io-mon
      # accepts a sealed table of each image's inline syscall sites
      # (`io_mon/inline_site_table`, `FsSnoopRequest.inlineSiteTables`), so the
      # engine computes a compiler image's sites once per build instead of
      # every monitored process decoding it again. The range also builds the
      # debug shim at the stated -O level and injects native ARM64 children on
      # Windows on Arm.
      # Bumped 73572696 -> efe6dc5b (2026-11-19, io-mon `agents`): io-mon's
      # command line is a clispec description (`io_mon/cli_description`,
      # parsed by `io_mon/cli`), which repro mounts under `repro debug io
      # monitor` and `repro internal io monitor`; this revision is the first
      # that has it, so the engine does not build against an older pin. The
      # range also keys the macOS EndpointSecurity subtree view on the audit
      # token and fences the capture (ae0bf6f).
      # Bumped efe6dc5b -> 8b8faa81 (2026-11-19, io-mon `agents`): the
      # mountable description uses nim-cli-spec's `cliUnbound` instead of a
      # copy of its own, so it needs nim-cli-spec fcd5b30 (`clispec/splice`),
      # the revision this flake pins.
      # Bumped 8b8faa81 -> b1c32599 (2026-11-22, io-mon `agents`): the Linux
      # preload shim compiles for AArch64 again. 14345cc (inside the previous
      # pin) declared the x86-64-only site-table global unguarded, so every
      # linux-arm64 source build stopped at "undeclared identifier:
      # 'SiteTableView'". The range also keeps a late inline scan on the
      # startup scan's instruction boundaries (c4ab263).
      # Bumped b1c32599 -> 13659436 (2026-11-24, io-mon `agents`): every
      # compile of the Linux shim links with `--as-needed` ahead of Nim's
      # `-lm -lrt -ldl -pthread`, and with `-static-libgcc`, from io-mon's
      # `linux_preload.nim.cfg` (e40577a), so the shim this repo's
      # `reprobuild.test_fixtures.monitor_shim` edge links needs only
      # `libc.so.6` and the loader, as io-mon's builder's does. The range
      # also records each path-resolution observation once per process
      # (3d3077a).
      # Bumped 13659436 -> 02206627 (2026-11-25, io-mon `agents`): on macOS
      # `gcc` and `g++` get a toolchain drop-in like `cc` and `clang`, so a
      # monitored edge whose bare `gcc` resolves to the SIP-protected
      # `/usr/bin/gcc` shim (the C conventions' link edge on a Nix host) is
      # observed and can be cached instead of re-running on every build.
      # Bumped 02206627 -> 02ec1410 (2026-11-25, io-mon `agents`): io-mon
      # builds against nim-stackable-hooks 0ada76e, the revision this flake
      # now pins, so its ARM64 Windows shim has the ARM64 inline hook and
      # entry park it injects and audits with.
      # Bumped 02ec1410 -> 1c1aa67 (2026-11-25, io-mon `agents`): the shim's
      # spawn hook leaves a hybrid ARM64X grandchild (cmd.exe started in x64
      # mode on Windows on Arm) uninjected through the shared machine gate in
      # nim-stackable-hooks ec6b02d, instead of timing out its park.
      # Bumped 1c1aa67 -> b040a04 (2026-11-30, io-mon `agents`): on macOS a
      # signal handler whose hook re-enters the shim while the interrupted
      # hook holds a shim lock forwards the call and reports the skipped
      # evidence, instead of waiting on the lock its own thread holds.
      # Bumped b040a04 -> 26b630b (2026-11-30, io-mon `agents`): on macOS no
      # signal handler runs inside the shim's own work (it holds asynchronous
      # signals for that work and reports a record a handler abandons), and
      # the shim allocates only from its own heap, never from libmalloc.
      # Bumped 26b630b -> ece52fc (2026-12-01, io-mon `agents`): an agent
      # harness that wraps the build can name its one daemon connection in
      # REPRO_MONITOR_BLESSED_DAEMON, and on macOS that connect is no longer a
      # monitor loss and the harness's own work in the action is elided and
      # counted. The .iomon format is version 3 (a new record kind), so the
      # engine must read with this io-mon to read what this shim writes.
      # Bumped ece52fc -> 24ac1b8 (2026-12-02, io-mon `agents`): two soundness
      # fixes. While the harness's library was busy, ece52fc also elided its
      # connects and library loads, so a library it loaded first hid the
      # program's own later load of it (narrowed in 7d120f3). And the shim
      # obeyed REPRO_MONITOR_BLESSED_DAEMON as found in the environment, where
      # any build step can set it for its own children: until a pin written by
      # the monitor's host proves the value is the action's, a variable that
      # parses now blesses nothing on macOS or Linux (blessed=refused-unpinned).
      # Bumped 24ac1b8 -> 3171885 (2026-12-02, io-mon `agents`): 24ac1b8's
      # Linux shim does not compile with GCC (the busy-object client list was
      # passed as a const pointer); 3171885 fixes it. Between them the
      # blessing pin moved into the shared-memory set, which needs
      # nim-shm-gset-src fbb5cf9.
      # Bumped 3171885 -> a193a6c (2026-12-03, io-mon `agents`): on Linux the
      # shim keeps SIGTRAP, which its patched raw-syscall sites depend on, and
      # gives the monitored program a virtual view of SIGTRAP's disposition
      # and mask. A program that installs its own SIGTRAP handler or blocks
      # the signal (a debugger, the Go runtime under cgo) now runs as it does
      # unmonitored instead of dying at the next patched site.
      # Bumped a193a6c -> 7d3b979 (2026-12-03, io-mon `agents`): on Linux a
      # trapped vfork, clone with CLONE_VM and no child stack, and sigaltstack
      # now run on the program's own stack through per-site resume stubs
      # instead of inside the SIGTRAP handler. A cgo Go program that started a
      # subprocess under the shim exited 0 with the rest of its output lost,
      # and a Go thread could die with "non-Go code disabled sigaltstack".
      # Bumped 7d3b979 -> 6fb77e2 (2026-12-04, io-mon `agents`): on Linux a
      # trapped call whose effect lives in the interrupted context (a signal
      # the program sends itself, a blocking call a signal can interrupt,
      # rt_sigprocmask, the mask-taking waits, an inline rt_sigreturn) runs
      # in the program's own context through a per-site resume stub, so a
      # signal handler gets the program's frame instead of the shim's. Also
      # brings io-mon's SIGTRAP saved-mask and shell-window fixes and drops
      # io-mon's nim-shm-queue dependency.
      # Bumped 6fb77e2 -> 0e76510 (2026-12-05, io-mon `agents`): the Linux
      # shim build no longer fails with `rmdir ... Directory not empty` when
      # the Nim compiler writes a by-product beside `--out` (e5e2e3b), and
      # links its symbol-version script and private heap without probing
      # `getconf` (0e76510). On Linux the shim also carries the virtual
      # SIGTRAP block to CLONE_SETTLS tasks. io-mon's nim-cli-spec,
      # nim-shm-gset and nim-stackable-hooks pins equal this flake's.
      # Bumped 0e76510 -> 82e4ce5 (2026-12-06, io-mon `agents`): a program
      # linked with a static AddressSanitizer runtime no longer aborts with
      # "attempting double-free" before main when the Linux shim is preloaded
      # (1665185: the shim never re-enters real-function resolution on a
      # thread). On Linux SIGTRAP also stays virtual across an SA_SIGINFO
      # handler's uc_sigmask, and 32-bit ARM's time64 waits strip the trap
      # signal. io-mon's nim-cli-spec, nim-shm-gset and nim-stackable-hooks
      # pins equal this flake's.
      # Bumped 82e4ce5 -> 5693a90 (2026-12-07, io-mon `agents`): a capture
      # has a byte budget (8 GiB unless raised) on both transports, past
      # which it stops writing and the edge is incomplete; the macOS
      # fragment writer writes a repeated observation once per thread and
      # never records the monitor's own transport as evidence; and a
      # terminated host releases its tree and its scratch directory.
      # io-mon's nim-shm-gset pin moves with it, to d0bef92.
      # Moved 5693a90 -> b6b4b79 (2026-12-10, io-mon `dev` and an ancestor of
      # `agents`), the revision codetracer's lock pins: the Linux shim keeps
      # its Nim runtime out of its dynamic symbols, a monitored host takes
      # over the shim's terminating-signal handlers, a host with no set of its
      # own drops an inherited REPRO_MONITOR_DEP_SHM, and Windows enforces the
      # capture budget on its fragment files. No exported Nim symbol changes.
      # Moved b6b4b79 -> 0bc2eb0 (2026-12-27, on io-mon `agents`): with
      # -d:ioMonGlibcPrivateHeap the shim binds malloc, calloc, realloc and
      # free to hidden aliases of its private heap instead of through the
      # linker's --wrap, which zig cc refuses, so the shim edge links for a
      # zig glibc target such as armv7-unknown-linux-gnueabihf; and the shim
      # compiles, starts, reads files and writes loss records correctly on
      # 32-bit ARM. b6b4b79 is an ancestor. io-mon at 0bc2eb0 pins
      # nim-shm-gset b87e0d7 and nim-stackable-hooks af4cc49, fast-forwards
      # of this flake's d0bef92 and 88de09a; the shim compiles against this
      # flake's two, which this move deliberately leaves where they are.
      url = "github:metacraft-labs/io-mon/0bc2eb0462236b1818cc2fd30b495270212222c5";
      flake = false;
    };
    nim-shm-gset-src = {
      # nim-shm-gset ships the ``shm_gset`` package: a lock-free grow-only set
      # (G-Set / join-semilattice CRDT over opaque byte blobs — idempotent
      # slot-claim CAS, no deletion, file-backed shards, app-id-scoped reaper).
      # It is io-mon's PRIMARY Linux dependency-capture transport (Candidate C of
      # the Lossless Event Capture campaign): dedup-at-source so ``configure`` /
      # ``cmake`` probe storms collapse to the *distinct* dependency set. io-mon's
      # config.nims reads SHM_GSET_SRC (then falls back to a ``../nim-shm-gset``
      # sibling); the sandboxed package build + override-free CI jobs have no
      # sibling, so seed it from here.
      # Pin c9048e9: it retains AttachFailure and uses a boot-stable Darwin
      # identity instead of a wall-clock second. Writer liveness requires this
      # stability; its authoritative probe additionally rejects OS errors
      # because shard warm-up tolerates uncertainty but live-writer reclamation
      # does not. Keep this URL, flake.lock, and .github/sibling-repos aligned.
      # Bumped c9048e9 -> 6333cc9 (2026-10-30, `agents`): a new shard file is backed
      # with storage at creation (`posix_fallocate`). With `/tmp` full, the previous
      # ftruncate-only sizing let the first header store through the MAP_SHARED
      # mapping fault with SIGBUS inside `reprobuild internal io monitor` (rpi2,
      # about one cold `repro infra plan` in five); it is ENOSPC at creation now.
      # Bumped 6333cc9 -> 7bc81ad (2026-11-11, `agents`) with io-mon-src 7a9b2f33:
      # io-mon's writer (c8bc874) calls `emitNoGrow`, an async-signal-safe
      # insert that never grows the set, which 6333cc9 does not have.
      # Bumped 7bc81ad -> 34ef30c (2026-11-20, `agents`): an insert whose newest
      # shard will not map, and a reader walk that skips a shard whose file is
      # present but would not map, both bump `growthFailed`, so enumerateEdge
      # no longer honours a completeness claim from a walk that missed
      # elements. Generation-stamped counters saturate instead of wrapping.
      # Bumped 34ef30c -> fc0c744 (2026-11-21, `agents`): `markShardDrained` refuses
      # the shard inserts target, `insertShardIndex` names it, and an insert
      # into a drained target counts a growth failure and grows past it.
      # flattenChain bounds its range by `insertShardIndex`.
      # Bumped fc0c744 -> 803a4fa (2026-11-22, `agents`): a reader handle
      # remembers a shard index it found retired and no longer stats it on
      # every walk, so a lookup by an engine that attached after a flatten
      # performs no syscall once warm.
      # Bumped 803a4fa -> fbb5cf9 (2026-12-02, `agents`) with io-mon-src
      # 3171885: a producer can read a policy control word, which io-mon uses
      # to carry the blessing pin.
      # Bumped fbb5cf9 -> d0bef92 (2026-12-07, `agents`) with io-mon-src
      # 5693a90: a chain can carry a byte budget, enforced wherever it grows
      # (io-mon's capture budget on the Linux set), and a pool retires a
      # chain that grew on release instead of keeping it idle.
      url = "github:metacraft-labs/nim-shm-gset/d0bef92147533b0767246dc37f0340c358c91e0d";
      flake = false;
    };
    nim-cli-spec-src = {
      # nim-cli-spec ships the ``clispec`` package: the ``cli:`` description
      # language and its typed CLI model. repro_project_dsl builds every
      # ``executable … cli:`` block on it, so every DSL, recipe and provider
      # compile imports it. config.nims reads CLI_SPEC_SRC (after a
      # ``../nim-cli-spec`` sibling); the sandboxed package build + override-free
      # CI jobs have no sibling, so seed it from here — exactly like
      # nim-shm-gset-src. Keep this URL, flake.lock, repro.lock and
      # .github/sibling-repos aligned.
      #
      # Bumped 2026-11-26 from dc7c08a to 4b25b3f, nim-cli-spec's `agents`
      # tip. Its f1abde5 keeps source locations beside the model, not in it:
      # the generators repro_project_dsl and repro_cli_support call
      # (``cliModelTypeChecks``, ``cliConfigTableCode``, ``cliProgramCode``,
      # ``cliGrammarOf``) take a ``CliLocatedModel``, and the model and
      # grammar types lost their ``sourceFile``/``sourceLine`` fields. Every
      # recipe compile imports repro_project_dsl, and a workspace's
      # ``../nim-cli-spec`` sibling at or ahead of this pin is what that
      # compile reads, so a pin behind f1abde5 left no recipe compiling in a
      # workspace synced to `agents`. The confutils pin below moves with it:
      # its clispec bridge calls the same generators.
      #
      # Bumped 2026-12-11 from 4b25b3f to f84589d, the revision the
      # nim-entrypoints pin below (c661eba) pins, with nim-exec-protocols
      # ad6901b: both moved to the test/2 protocol together.
      #
      # Bumped 2026-12-12 from f84589d to 5817baf: ``cliOwnCommandLine``
      # declares ``main`` and writes the program's note only in a build that
      # holds ``main``, so a test-only build no longer carries the completion
      # protocol.
      url = "github:metacraft-labs/nim-cli-spec/5817bafe7289d7da947120ad818ba78c74cd2ca6";
      flake = false;
    };
    nim-entrypoints-src = {
      # nim-entrypoints ships the ``entrypoints`` package: the declarative
      # description of a program's entry points (and what each one reads from
      # its environment) that repro's command line is being moved onto. It is a
      # leaf library needing only the standard library; the ``compat/`` shims
      # in that repository are not part of the pin. config.nims reads
      # ENTRYPOINTS_SRC (after a ``../nim-entrypoints`` sibling); the sandboxed
      # package build + override-free CI jobs have no sibling, so seed it from
      # here, exactly like nim-cli-spec-src. Keep this URL, flake.lock,
      # repro.lock and .github/sibling-repos aligned.
      #
      # Bumped 2026-12-11 from d7edafa to c661eba: its tests entry answers
      # test/2 and its note lists it, which runPerTest reads.
      #
      # Bumped 2026-12-12 from c661eba to 7faba39: a build that names no
      # entries holds ``main`` plus the entries its libraries enable by
      # default, so a ``describeProgram`` binary built with no define has the
      # four self-description entries; a ``-d:entrypoint`` list is obeyed
      # exactly (``-d:entrypoint=main`` builds ``main`` alone).
      url = "github:metacraft-labs/nim-entrypoints/b84c27235a679bd3b4d1174c8c5d5a34b9753764";
      flake = false;
    };
    nim-exec-protocols-src = {
      # nim-exec-protocols ships the ``exec_protocols`` package: the
      # Executable Protocol Note's writer, registry, reader and protocol ids
      # (the plain-text list of protocols a program answers, carried in its
      # own file). nim-entrypoints and nim-cli-spec import it, and so does
      # ct_test_nim_unittest: runPerTest's producer reads a test binary's
      # note with its reader and speaks the test protocol its ``ids`` names
      # (``test/2`` from ad6901b on). A leaf library needing only the
      # standard library. config.nims reads EXEC_PROTOCOLS_SRC (after a
      # ``../nim-exec-protocols`` sibling); seeded from here like
      # nim-entrypoints-src. The Nim fork (nim-fork-src) vendors an older
      # copy under its ``dist/nim-exec-protocols`` for its own
      # ``std/unittest``, which this pin no longer follows. Keep this URL,
      # flake.lock, repro.lock and .github/sibling-repos aligned.
      url = "github:metacraft-labs/nim-exec-protocols/ad6901b8f6d17e4d394d009b18bde41c4a7faa3c";
      flake = false;
    };
    nim-confutils-src = {
      # nim-confutils (the metacraft-labs fork; mainline ``codetracer``) ships
      # ``confutils/clispec_config``: confutils instantiated over a clispec
      # description. repro's own command line is such a description
      # (``repro_cli_support/cli_program``), so the engine compile imports it.
      # The clispec bridge and its layers are imported, and the TOML adapter
      # (``confutils/layers/toml_source``), through which the configuration
      # writers validate a whole file (it needs ``toml_serialization``,
      # vendored here); the package root (no ``src/``) is the import path. config.nims reads CONFUTILS_SRC (after a ``../nim-confutils``
      # sibling) exactly like CLI_SPEC_SRC. Keep this URL, flake.lock,
      # repro.lock and .github/sibling-repos aligned.
      #
      # Bumped 2026-11-26 from f85c716 to 7ac80e9, the ``codetracer`` tip:
      # ``cliConfigurationCode`` and ``cliClassicGrammarCode`` take
      # nim-cli-spec f1abde5's ``CliLocatedModel`` and place their
      # diagnostics through the grammar's locations, so the bridge compiles
      # against the nim-cli-spec pin above. f85c716 does not.
      url = "github:metacraft-labs/nim-confutils/7ac80e942f9d63fd58097c356ef5c64fa2987109";
      flake = false;
    };
    nimcrypto-src = {
      url = "github:cheatfate/nimcrypto/69eec0375dd146aede41f920c702c531bfe89c6b";
      flake = false;
    };
    bearssl-src = {
      # Submodules=1 pulls bearssl/csources (the upstream BearSSL C tree
      # nim-bearssl wraps); without it the bindings compile but link-fail.
      # The git+https URL form preserves the submodule flag through the lock
      # (the github: + ?submodules=1 form drops it on lock).
      url = "git+https://github.com/status-im/nim-bearssl?submodules=1&rev=9a4eed052abbded2d94feaf3f5bbd95a30ec4671";
      flake = false;
    };
    # nim-stackable-hooks (the framework the macOS monitor shim migrated to in
    # 86cb1bf). The package build compiles repro_monitor_hooks against it, so —
    # like bearssl-src — it must be supplied as a source input; the dev shell
    # resolves it from the sibling checkout, but the sandboxed package build has
    # no sibling and otherwise fails with "cannot open file: stackable_hooks/…".
    #
    # THE INPUT NAME IS LOAD-BEARING, and it is why this was called
    # ``stackable-hooks-src`` until 2026-08-26 and is not any more. `.envrc`
    # sets ``NIX_FLAKE_OVERRIDE_AUTO=1`` with
    # ``NIX_FLAKE_OVERRIDE_AUTO_STRIP_SUFFIXES=-src``: the auto arm strips the
    # suffix off each input name and overrides the input when a sibling
    # DIRECTORY OF THAT EXACT NAME exists. ``stackable-hooks-src`` stripped to
    # ``stackable-hooks``; the checkout is ``../nim-stackable-hooks``, so the
    # auto arm matched nothing and this was the ONLY sibling-backed input in
    # the flake still resolving to its lock pin while every other one tracked
    # the working tree. The pin then sat 30 commits behind the sibling, across
    # ``6a53408`` ("Windows injector: an explicit child environment"), which
    # added ``runWithMonitorShim``'s ``env`` parameter and
    # ``WindowsInjectionResult.rootPid`` / ``.monitoringSkipped`` /
    # ``.skipReason`` — all four read by io-mon's Windows arm
    # (``fs_snoop.nim`` ~1439 and ~1965). So reprobuild's Windows arm compiled
    # io-mon against a stackable_hooks that did not have the fields io-mon
    # names, and nothing said so: ``scripts/check_dev_shell_env.sh``
    # reconciled only inputs that WERE overridden, which is precisely the set
    # this one was missing from. That blind spot is now closed by the
    # sibling-vs-override check in that script, but the name is the fix —
    # match the directory convention every other input follows and the auto
    # arm reaches it without anyone having to remember.
    nim-stackable-hooks-src = {
      # Pinned to the rev that carries ``platform/linux_preload`` (and the rest
      # of io-mon's stackable surface); the older lock lacked it, so
      # io-mon's ``linux_preload_runtime.nim`` failed with "cannot open file:
      # stackable_hooks/platform/linux_preload" in both the sandboxed package
      # build and ``just bootstrap``.
      #
      # Bumped to the rev that additionally carries the Linux x86_64
      # syscall-scanner rel32 guard (``looksLikeLinuxX8664Syscall`` /
      # ``visitLinuxX8664SyscallMemory`` reject a ``0f 05`` sitting inside a
      # ``call``/``jmp rel32`` displacement). Without it the monitor shim's
      # INT3 syscall-trap patcher corrupted the ``call rmdir@plt`` displacement
      # in glibc/Nim ``removeDir`` (``e8 0f 05 fa ff``) and SIGILL'd every test
      # that removes a directory (e.g. isonim-tui
      # ``test_snapshot_six_formats_recorded``). The dev shell exports this
      # source as ``STACKABLE_HOOKS_SRC`` and ``build_shim.sh`` honors it, so
      # the store pin — not the sibling — is what ``just build`` (and CI)
      # actually compiles the shim from; the old pin therefore produced a
      # crashing shim even though the local sibling was already hardened.
      #
      # Bumped from 30f69b6 to the ``dev`` tip 41ab1b9. The override reaching
      # the sibling does NOT make this pin cosmetic: the sandboxed package
      # build, the override-free ``lint`` / ``nix-build`` CI jobs and any
      # non-workspace consumer resolve the source from here and from nowhere
      # else, so the pin and the sibling have to agree or the two builds are
      # different builds. 41ab1b9 is the revision that carries the explicit
      # Windows child environment (``6a53408``) io-mon's ``fs_snoop`` Windows
      # arm compiles against; 30f69b6 predates it.
      #
      # Bumped to 49006c3 for the reason the paragraph above gives: the pin and
      # the sibling HAD stopped agreeing, which is the exact condition that
      # makes them two different builds. A `repro flake refresh-lock` run moved
      # `locked.rev` to 49006c3 without touching this url, and nix matches a
      # lock entry on its ORIGINAL ref alone, so this line read as 41ab1b9 while
      # every build fetched 49006c3 — silently, with no warning. The engine now
      # declines to move a pin stated here; this repairs the existing instance.
      #
      # 41ab1b9 is an ANCESTOR of 49006c3, so the explicit Windows child
      # environment (``6a53408``) this pin was chosen for is carried forward.
      #
      # Bumped to 72f5782 (nim-stackable-hooks#8): the Windows injector no
      # longer resumes a slow child mid-injection. It waits while the child
      # lives, and past a hard deadline terminates it and fails the spawn
      # instead. 5125869 is an ancestor.
      #
      # Bumped to 3b99d26 (2026-10-03), the published `agents`/`dev` tip; 72f5782
      # is an ancestor.
      #
      # Bumped to 4aa8892 (2026-10-11), the published `agents`/`dev` tip;
      # 2a7c5f7 is an ancestor and only `flake.lock` differs.
      #
      # Bumped to c6602ce (2026-10-14), the published `agents`/`dev` tip;
      # 4aa8892 is an ancestor. Windows entry parking borrows a parked thread
      # with a real call, so a CET shadow stack accepts it, and stays within
      # the declared x86 child architecture. Only `windows_entry_park.nim`
      # changes under `src/`.
      #
      # f51e0ab advances the workspace pin with Windows injection diagnostics;
      # the Darwin source is unchanged.
      # 600f2a8 additionally carries caller/target Windows injection diagnostics.
      # Keep this pin aligned with the synced, published workspace dependency;
      # the pre-push gate rejects a pin that lags that checkout.
      # ff7eb18 (2026-10-16, the published `agents`/`dev` tip; 3af63afc is an
      # ancestor) brings ab71ccb (2026-10-15), which rejects protected symlink
      # hops in SIP tool resolution; only ``propagation.nim`` changes.
      # 4f8f7e60 aligns this pin with the workspace's agent landing branch;
      # its additions since ff7eb18 affect Windows hook freezing only.
      # 6082ee94 keeps the graph build aligned with the synced landing branch;
      # its source change assigns injected Windows roots to the caller's job.
      # 059c549 (2026-10-22) moves with io-mon-src: io-mon names the Windows
      # borrow-timeout policy (BorrowTimeoutPolicy), which exists only from
      # 059c549 on; its additions since 6082ee94 are Windows-only.
      # Bumped 059c549 -> 3af8a4e (2026-10-30, `agents`): the 32-bit ARM (armhf)
      # raw-syscall substrate (glibc `syscall` body patch, svc->udf inline trap on
      # SIGILL, ucontext capture/replay, Elf32 vDSO) io-mon e0fe6b44 compiles against.
      # Bumped 3af8a4e -> 7533478 (2026-10-30, review fixes): the ARM body patch
      # writes its target word first; the ARM restore is idempotent; the armhf
      # test preserves r7.
      # Bumped 7533478 -> c1d55ce (2026-11-05) with io-mon-src: io-mon e66e05c9
      # imports `platform/linux_image_code_ranges`, which arrives in c1d55ce.
      # Bumped c1d55ce -> d715806 (2026-11-14): the `agents-to-dev-2026-11-01`
      # promotion merge, now the tip of both `dev` and `agents`. Its tree is
      # identical to c1d55ce, but a checkout synced to either branch is at this
      # commit, and the engine refuses a placed sibling off its pin.
      # Bumped d715806 -> c34e325 (2026-11-16) with io-mon-src: io-mon
      # 73572696 is built against it; it makes the raw syscall entries safe
      # for CLONE_VM clones.
      # Bumped c34e325 -> 0ada76e (2026-11-25) with io-mon-src: the Windows on
      # Arm64 backend (ARM64 inline hook, entry park, borrowed calls) and the
      # root injector's machine gate. A root no shim of the engine can serve
      # (a native ARM64 action under the x64 engine on Windows on Arm, or an
      # ARM64X image started in x64 mode) now runs uninjected and is
      # reported as an unmonitored-subtree loss instead of failing the action
      # with CreateRemoteThread err=6.
      # Bumped 0ada76e -> ec6b02d (2026-11-25) with io-mon-src: grandchild
      # propagation applies the same machine gate, so an ARM64X system
      # program started in x64 mode by a monitored x64 process is left
      # uninjected instead of timing out the park.
      # Bumped ec6b02d -> cbcc139 (2026-11-30) with io-mon-src: the SIP
      # check canonicalises into a buffer it allocated, which the macOS
      # shim's private heap requires.
      # Bumped cbcc139 -> 88de09a (2026-12-05): documentation only, to match
      # io-mon `agents` (8327b59), so one ../nim-stackable-hooks sibling
      # satisfies both repositories' pins.
      url = "github:metacraft-labs/nim-stackable-hooks/88de09a62b23204bac9ca3dd2660822213221863";
      flake = false;
    };
    reprobuild-ct-test-runner-src = {
      # The run-side ``ct_test_runner_adapter`` — the in-process
      # ``TestRunner`` adapter reprobuild installs (it depends only on the
      # ``repro_test_adapters`` contract, not the engine). config.nims
      # reads REPRO_CT_TEST_RUNNER_SRC to thread it onto Nim's --path.
      # (The build-side typed-tool — ct_test_interface / ct_test_nim_unittest
      # / ct_test_unittest_parallel — now lives in-tree under libs/.)
      url = "github:metacraft-labs/reprobuild-ct-test-runner";
      flake = false;
    };
    reprobuild-test-adapters-src = {
      # The ``TestRunner`` cross-cutting contract (Nim package
      # ``repro_test_adapters``). config.nims reads
      # REPRO_TEST_ADAPTERS_SRC to thread it onto Nim's --path; the dev
      # shell resolves it from the sibling checkout, but the sandboxed
      # package build has no sibling so we seed it from this input.
      url = "github:metacraft-labs/reprobuild-test-adapters";
      flake = false;
    };
    test-certificates-tools-src = {
      # The ``test_certificates`` Nim package: the reference implementation of
      # the test-certificate standard's local store, note framing and two-note
      # merge (test-certificates-spec Transport §2, §3.1). The engine links it
      # rather than keeping a second copy of those rules. config.nims reads
      # TEST_CERTIFICATES_TOOLS_SRC (then falls back to a
      # ``../test-certificates-tools`` sibling); the sandboxed package build
      # has no sibling, so seed it from here. Pinned at an ``agents`` commit
      # (the first that lets the caller name its git, ``PushOptions.gitExe``)
      # until the v0.1.0 tag carries it; then it moves to the tag, with
      # `repro lock update`, which moves this URL, flake.lock and repro.lock
      # together (CI clones the sibling at repro.lock's revision).
      # Moved 4b395de -> a726655 (2026-11-14), the sibling's `agents` tip: the
      # version now lives inside src/, so a consumer that ships src/ alone
      # compiles. 4b395de is an ancestor.
      url = "github:metacraft-labs/test-certificates-tools/a726655886808d1062390d05c50f4fce03150eb4";
      flake = false;
    };
    # A source-only input was removed from this set, and this note is where
    # a future reader finds out why rather than re-deriving it -- it names
    # no repository on purpose, because the removal was about a dependency
    # that did not exist rather than about any particular tree.
    # The variable that threaded it onto Nim's ``--path``
    # lost its last reader at ``86cb1bf6`` (the migration onto
    # ``nim-stackable-hooks``), and the wrapper set, the dev-shell export,
    # the lint hook and both derivation attributes followed it out. What
    # kept the input alive after that was a single line in the
    # package-closure assertion below -- an assertion the package could not
    # satisfy, because nothing threaded the source into the package either.
    # Measured before removal: the store path appeared ZERO times in
    # ``nix derivation show .#packages.<system>.reprobuild``, so no output
    # closure could ever contain it, and the check that required it is run
    # by nothing in CI or the Justfile. Adding a source input that no
    # derivation consumes costs every downstream lock a node -- see the gate
    # in ``tests/unit`` that walks this file's lock.
    # ── CodeTracer: read from the organisation's single CodeTracer pin ──────
    # The pin set (metacraft-pm how-to-distribute-new-reprobuild-versions-
    # internally.md, "one pin set in the CI actions repository"). Its flake has
    # no inputs and one output, `pins`; this flake reads `pins.codetracer`
    # (`pins/codetracer.json`) and keeps no CodeTracer revision of its own.
    # Moving CodeTracer here is `nix flake update metacraft-github-actions`
    # after the pin moved there, plus the `.github/sibling-repos` entries that
    # `checks.<system>.ct-trace-format-pin-coherence` holds to it.
    metacraft-github-actions = {
      url = "github:metacraft-labs/metacraft-github-actions/dev";
    };
    # The OVERRIDE SLOT for the CodeTracer source, not a pin. CodeTracer owns
    # ``ct-test`` (``src/ct_test/``, built as ``ctTestTools`` below) and the
    # process seam ``src/ct_incremental_adapter.nim`` that ``config.nims`` puts
    # on Nim's ``--path``; both are built from the CodeTracer source that
    # ``codetracerSrc`` in ``outputs`` resolves, which is:
    #
    #   * by default, the pinned revision: ``builtins.fetchTree`` by the pin's
    #     rev and narHash (nix/codetracer-pin.nix). Source only -- CodeTracer's
    #     own flake is never evaluated, because it drags in the Electron,
    #     frontend and db-backend toolchains, none of which ``ct-test`` needs;
    #   * when this input is overridden, the override:
    #     ``--override-input codetracer-src path:../codetracer``, which the
    #     ``.envrc`` auto-override (NIX_FLAKE_OVERRIDE_AUTO, ``-src`` suffix)
    #     emits whenever a ``../codetracer`` sibling exists. Overriding a source
    #     input to a path copies the whole working tree into the store (6.1 GiB
    #     measured for a working checkout, against tens of MB for the pin).
    #
    # A flake input's url cannot be computed from another input, so the slot
    # ``follows`` the pin set: that costs no lock node and names no revision,
    # and ``outputs`` reads "this input is still the pin set" as "not
    # overridden".
    #
    # The trace-format source CodeTracer is compiled with is not an input
    # either: it is the revision the CodeTracer source's own ``repro.lock``
    # names for codetracer-trace-format-nim, derived at evaluation time (see
    # nix/codetracer-pin.nix and ``ct-trace-format-pin-coherence``).
    #
    # The pinned source is exported as ``CODETRACER_PINNED_SRC``. THE NAME IS
    # DELIBERATELY NOT ``CODETRACER_SRC``: that variable is a user override,
    # and ``config.nims`` reads it first, a ``../codetracer`` sibling second
    # and this pin only third, so a developer editing the seam sees the edit
    # immediately and an unset variable still means unset.
    codetracer-src = {
      follows = "metacraft-github-actions";
      flake = false;
    };

    # ── reprobuild Nim toolchain: the metacraft-labs/nim fork ──────────────
    # The fork (codetracer-nim, Nim 2.3.1 devel) replaces nixpkgs'
    # nim-unwrapped-2.2.4. It carries a compiler effect-inference fix (so
    # `std/streams`/`std/json` compile under `--mm:orc -d:useNimRtl`, which stock
    # 2.2.x rejects) plus CodeTracer's column-aware tracer. Built koch-boot-free
    # by nix/pkgs/by-name/re/reprobuild/nim-fork.nix. The fork uses the
    # ``git+https`` clone form (the git wire protocol) rather than the
    # ``github:`` form, because its codeload tarball endpoint 404s even for
    # anonymous callers while the anonymous clone works and produces a
    # byte-identical narHash; the
    # compiler itself imports the three vendored deps below (trace/stew/results).
    #
    # This revision also renders the source location that `check` / `require` /
    # `expect` / `assert` plant into the expanded body as a package-anchored
    # canonical path (`tests/a/t.nim`, `std/tables`) instead of an absolute one.
    # Those literals are hashed verbatim into every test's `--list-json`
    # `bodyHash`, so before it the catalog changed with the checkout directory
    # and the stdlib install path, and two hosts building the same commit
    # agreed about nothing. The rendering is anchored on the PACKAGE ROOT, which
    # this repository supplies twice over — see the notes beside
    # `switch("path", ".")` in `config.nims` and at the top of
    # `reprobuild.nimble`, and the guard in
    # `tests/unit/test_package_root_anchor.py`.
    #
    # Advanced from 4e93a8a4 to the `codetracer` tip. That is eight commits,
    # revCount 23089 -> 23097: three changes and their three merges, plus a
    # documentation commit and its merge that add `doc/intern.md` and touch no
    # compiler or stdlib source. Nothing else rides along:
    #
    #   * The five per-case metadata fields the protocol advertises can now
    #     take a second value. `xfail`, `tags`, `group`, `threadsRequired` and
    #     `deterministic` were literals in the emitter, so a consumer could
    #     carry all five, assert that it had carried them, and be asserting on
    #     something no input could change. They now have a source — the test
    #     author — every default is what the field held before, and the module
    #     gained a written conformance contract for the other producers a
    #     project may put behind these flags. Before this commit the syntax did
    #     not compile at all (`unknown named parameter: xfail`).
    #
    #   * A body hash no longer depends on the bodies above it. A hygienic
    #     template local was identified by its gensym name, whose counter
    #     records how many template expansions preceded it IN THE MODULE, so
    #     adding an assertion above a test moved that test's `bodyHash`.
    #     `check`, `require` and `expect` all reach such a local by way of
    #     `fail`, so this bump rehashes every test body that uses an assertion
    #     macro, and only those. The hash is the incremental runner's re-run
    #     signal, so the movement costs one full re-run and then stops costing:
    #     what it buys is that an edit above a test no longer re-runs it.
    #
    #   * The three stdout-bearing protocol modes own descriptor 1. `--list`,
    #     `--list-json` and `--catalog -` write their document to the same
    #     channel the program prints on, and a suite body runs during
    #     REGISTRATION in every mode — so an ordinary `echo` in one could make
    #     the document unparseable, and on `--list`, which has no framing at
    #     all, a partial write fused onto the front of a real case name where
    #     no consumer could undo it. The module now dups the real stdout aside
    #     at initialisation and points fd 1 at stderr, emitting the document to
    #     the saved descriptor; the author's output stays readable on stderr.
    #     Both of this repository's consumers already keep the two streams
    #     apart, so they see a clean document rather than a merged one.
    #
    # Advanced again from 5c77edb2 to 0b5b5ec5. The fork now runs its stdlib
    # Testament category in CI and fixes std/unittest under the JavaScript
    # hot-code-reloading transform. The latter is required by CodeTracer's
    # monitored import/restore path: an initialized local could make the JS HCR
    # transform absorb the following try and emit an orphaned finally.
    #
    # Advanced from f902ddcb to 1e19cf26 for a compiler crash: after a
    # term-rewriting template fires (`warnExecCmdEx` and its siblings in
    # repro_core/ambient_execution.nim), the compiler folded constants over the
    # rewritten statement including its type sections and declared types, and
    # crashed (SIGSEGV, no position) on the untyped `typeOfIter` symbol that
    # `mapIt` leaves there. That is why
    # t_repro_test_runner_process_group_cleanup.nim could not import the whole
    # `repro_daemon_core` facade; it does again. Riding along: a cgen fix that
    # passes a raising call's temporary to its destructor the way the
    # destructor takes it, and VM/NimScript trace recording changes (exact I/O
    # event kinds, one value-carrying step per recorded position).
    #
    # Advanced from fa222005 to 73545515 for the search path of every OTHER
    # compile. The
    # fork's global `config/nim.cfg` listed `$nim/dist/nim-stew`,
    # `$nim/dist/nim-results` and `$nim/dist/codetracer-trace-format-nim/src`,
    # the trees nim-fork.nix vendors only because the compiler itself imports
    # them. Every program this `nim` compiled saw them, so a project bringing
    # its own copy got two: in CodeTracer's dev shell, `nim c
    # src/ct/codetracer.nim` failed with an ambiguous `stew/ptrops.offset`
    # (codetracer-pm issue 2026-10-22-dev-shell-nim-cannot-compile-ct-two-nim-
    # stew-copies-make-ptrops-offset-ambiguous). The paths now live only in the
    # configs of the fork's programs that import the library (its compiler,
    # nimsuggest, drnim, testament, and the test directories and koch steps
    # that link compiler modules). This repository is unaffected: it vendors
    # `libs/results` and `libs/nim-stew` and puts them on the path itself
    # (`config.nims`, and the engine's own `--path` set), and nothing here
    # imports the trace-format library. The separate CodeTracer ctTestTools
    # build names its results input explicitly below; it must not rely on
    # this compiler's former global paths. Riding along: two test files and a
    # doc/intern.md section (afb4372c..d2b52f7f), no compiler or stdlib change.
    #
    # Advanced from 73545515 to cdb6fd14 for the C backend's source maps. With
    # line tracing on (a debug build's default), every `.c.map` mapping behind
    # a `nimlf_` call pointed too early, because the map's byte offsets were
    # taken before the line-trace calls were expanded. A debugger that set a
    # Nim breakpoint through the map stopped on the wrong C line, and
    # CodeTracer's Nim MCR flow never stopped at its breakpoint (issue
    # 2026-10-24-d-and-nim-mcr-streaming-flow-tests-fail-once-ct-mcr-is-built).
    # One commit, in compiler/cgen.nim plus its test; this repository builds no
    # source maps, so only consumers that debug Nim output see the change.
    #
    # Advanced from cdb6fd14 to 22d525d8 so the compiler builds for a 32-bit
    # target: `newLineInfo` compared a line with `int high(uint32)`, which does
    # not fit in a 32-bit `int`, and `scripts/cross/build_linux_cross.sh`
    # could not build the `nim` an armhf host compiles its profiles
    # with. Riding along (cdb6fd14..d4ed733d, the fork's `codetracer` tip):
    # two compiler fixes (owning constructor temporaries under ARC; referent
    # hooks prepared for canonical references), two `std/macros` additions
    # (`getOwner`, completed copy-operation inspection) with their VM support,
    # and lock, test and Nix-shell commits that touch no compiler or stdlib
    # source.
    #
    # Advanced from 22d525d8 to a0fabc99 so type hashes no longer depend on
    # the checkout path: `sighashes.hashTypeSym` hashed the defining file's
    # absolute path into every RTTI hash, so the static add-on `repro` built
    # from one commit differed between two checkouts (~500 bytes of `of`
    # tokens and display tables); it now hashes the canonical module path.
    # Riding along (22d525d8..a33aa43d, the fork's `codetracer` tip): MSVC
    # `vccexe`/`vcvarsall` tool fixes and their tests, and a release-notes
    # document; no compiler or stdlib source.
    #
    # Advanced from a0fabc99 to 9a49ee3c: a0fabc99's canonical-path type
    # hash gave two copies of one package (same nimble name, same
    # in-package path) one type hash -- `of` confused their types. The hash
    # takes the absolute defining path again, as upstream does, and a build
    # that wants checkout-independent hashes asks for it with
    # `--typeHashPathMap:OLD=NEW` (scripts/build_addon_static.sh does).
    #
    # Advanced from 9a49ee3c to 197089cd (metacraft-labs/nim#16): the
    # compiler records its own message origins relative to the Nim root, so
    # a compiler built from a checkout names no path of it.
    #
    # Advanced from 197089cd to 8384ff3f: `std/jsonutils` decodes an `int64`
    # above `int.high` and a `uint32` above `int32.high` where `int` is 32
    # bits (wasm32, i386, JS) instead of raising a RangeDefect. 259a2595
    # rides along: `std/osproc` applies `workingDir` in the child process
    # instead of changing the parent's directory around the spawn.
    #
    # Advanced from 8384ff3f to bb0e8943: `std/osproc` creates the child's
    # pipes close-on-exec, so a child started with `startProcess` holds the
    # pipes only on fd 0, 1 and 2 and its own children inherit no further
    # copies; a grandchild that outlives the child no longer delays the
    # parent's end-of-file.
    #
    # Advanced from bb0e8943 to c47c55d1: the compiler starts a C compile,
    # assembly or link without `/bin/sh -c` when the command needs no shell
    # (`compiler/shellfreeexec.nim`), so a compile no longer reads the host's
    # `/bin/sh` and its libraries, which a monitored compile recorded as
    # inputs that another machine's shell does not match. Riding along
    # (bb0e8943..93793d47): `std/osproc` closes the child's pipes and reaps
    # it when a start fails, frees the clone child's stack by its base
    # pointer, and retries the error-pipe read and `waitpid` on EINTR.
    #
    # Advanced from c47c55d1 to 4a8c0b82: `staticExec` and `gorgeEx` start a
    # command made of plain and quoted words, or `cd <absolute dir> &&
    # [exec] <plain command>`, without `/bin/sh -c`, so a recipe compile
    # whose macros run a command at compile time no longer reads the host's
    # shell either. A program that cannot be started now reports the shell's
    # exit code (127 or 126) for the compiler's own commands too. One
    # commit, in compiler/gorgeimpl.nim and compiler/shellfreeexec.nim plus
    # their tests.
    #
    # Advanced from 4a8c0b82 to fde9384c, which carries it: `std/net` `send`
    # returns after a swallowed disconnect (no spin on a reset peer) and
    # resumes a short write at the written offset (upstream bb85d2dda5,
    # e2b2142a49; reprobuild-pm issue
    # 2026-11-15-pinned-nim-fork-lacks-upstream-net-send-fixes-...).
    #
    # Advanced from fde9384c to 85f8e3c2: `nimpretty`'s layouter keeps a
    # rejoined line break's indentation, lays a statement block opened inside
    # an expression right of the lines that open it, and treats a line led by
    # a closing bracket or following a comment as expression continuation,
    # so `just format` accepts the CLI-support module, which it refused with
    # "invalid indentation" before, and is idempotent on it.
    # Riding along: a closure environment is no longer moved while still
    # live (upstream #26256, with a test), and a macro expansion's sourcemap
    # maps each statement to its own line.
    #
    # Advanced from 85f8e3c2 to 0d9a9dcf: `nimpretty` (and so `just format`)
    # accepts every source the compiler's parser accepts, including routine
    # bodies that are only a doc comment and inline `#[...]#` comments, and
    # is at a fixed point on its own output, over every Nim source in this
    # repository. Before it, `just format` refused 24 of them and was not
    # idempotent on 23 more.
    # Riding along: nimsuggest runs a NimScript config once.
    #
    # Advanced from 0d9a9dcf to 4fda9ccd: a plain `std/unittest` binary
    # answers nim-entrypoints' run-time `tests` entry itself, as
    # `libs/ct_test_unittest_parallel` does for a binary linked with it.
    # `--entrypoint=list` names a `tests` entry listing every test,
    # `--entrypoint=tests --list` prints one name per line on stdout, and
    # `--entrypoint=tests --run-exact=<name>` runs exactly that test (an
    # unknown name exits 64). Before it, the binary read the arguments after
    # the selector as its own flags and filters, so `--run-exact` ran no test
    # and passed; `repro test` now collects such a binary per test instead
    # of as one `.whole-binary` run. The fork stands down where
    # nim-entrypoints or the shim owns the entry. Riding along: the
    # compiler drops two redundant conversions that stopped a
    # `-d:nimStrictMode` boot, with a strict-mode test (499ee2d3); the rest
    # is the fork's CI and its own `repro.lock` / `repro.nim` pins, no
    # compiler or stdlib source.
    #
    # Advanced from 1bfa8206 to 7f04ee8e. On the JS backend the compiler no
    # longer deep-copies (`nimCopy`) on iteration: an inline iterator called on
    # a case-object field (`for k, v in jsonObject`) bound a copy of the whole
    # table, and a by-value `pairs` / `items` (`-d:nimNoLentIterators`) copied
    # every element into a read-only loop variable (36d796bb). A nil converted
    # to a closure type is `null` instead of `null.bind(null)` (b5104766).
    # std/unittest's `test` works inside a generic: testImpl binds its own
    # symbols (7f04ee8e). Rides along: two vm_trace
    # fixes for static-block and macro traces (c54f8af5, d5982273).
    #
    # Advanced from 7f04ee8e to 10fef47b. A test-only build of a
    # `std/unittest` program (`-d:entrypoint=tests`) answers the `test/1`
    # protocol of the Executable Protocol Note
    # (https://github.com/metacraft-labs/nim-exec-protocols): it carries a
    # note listing `test/1`, written through a committed copy of that
    # library under the fork's `dist/`, runs each test where it is declared
    # as a classic build does, and under `--exec-protocol=test/1
    # --out=<file>` lists its tests or skips those it was not asked to run
    # (f5d691cb, a8514de6, in `std/private/unittestentry`). It declares the
    # constant `unittestTestOnly`, and its tests entry cannot be combined
    # with another entry point, so a test-only program that also enables an
    # entry of nim-entrypoints stops compiling, naming both. Every other
    # build is classic, and the run-time `--entrypoint=tests` entry the fork
    # answered from 4fda9ccd on is gone: `runPerTest` runs a plain
    # `std/unittest` or `ct_test_unittest_parallel` binary as one
    # `.whole-binary` run until it reads the note. When the first argument
    # is `--exec-protocol=<id>` or `--entrypoint[=<name>]`, `std/unittest`
    # reads none of its classic flags, and it claims standard output for a
    # classic document only from the first `suite` or `test` that runs
    # (10fef47b). In a test-only build `libs/ct_test_unittest_parallel`'s
    # `suite` and `test` are this `std/unittest`'s own. No compiler change
    # beyond `installer.ini` listing `dist/nim-exec-protocols`. Rides along: the
    # upstream-patches preparation of two compiler fixes (ce3273fb).
    nim-fork-src = {
      url = "git+https://github.com/metacraft-labs/nim?ref=codetracer&rev=10fef47b85dc02d4b09b5ae023a0f6dd84b5b93a";
      flake = false;
    };
    nim-csources-src = {
      url = "github:nim-lang/csources_v3/eeab3ac46e93f10efda8e58c4db02b9438319d71";
      flake = false;
    };
    # The codetracer-trace-format-nim source the Nim fork vendors and the
    # CodeTracer sources compile with is not an input: it is derived from the
    # CodeTracer source's own ``repro.lock`` (see ``codetracer-src`` above).
    nim-stew-src = {
      url = "github:status-im/nim-stew/83eb1157963b7f49351dbdd858355fa990bbe23c";
      flake = false;
    };
    nim-results-src = {
      url = "github:metacraft-labs/nim-result/df8113dda4c2d74d460a8fa98252b0b771bf1f27";
      flake = false;
    };
    # nim devel bundles `checksums` (md5/sha1, split out of the stdlib) into
    # dist/; the compiler imports it. Pinned to koch's ChecksumsStableCommit.
    nim-checksums-src = {
      url = "github:nim-lang/checksums/0b8e46379c5bc1bf73d8b3011908389c60fb9b98";
      flake = false;
    };
    # nim devel's compiler imports nimony/src/lib/treemangler; koch bundles it
    # into dist/ non-recursively. Pinned to koch's NimonyStableCommit.
    nim-nimony-src = {
      url = "github:nim-lang/nimony/bbfb21529845567c55b67d176354daef0e7d6c29";
      flake = false;
    };
    # The Nix provisioning contribution catalog. `reprobuild.lib`
    # (nix/lib/realizations.nix, `nixRealizationOf`) reads the contribution
    # records it publishes as data -- `provisioning-contributions.json`,
    # generated from its `repro.nim` and kept current by its own tests -- so a
    # Nix module consuming a profile's intent maps canonical package names to
    # nixpkgs attributes from ONE pinned catalog (reprobuild-pm spec
    # Gradual-Nix-To-Reprobuild-Migration.md §The Nix helper library).
    #
    # A flake input of THIS flake, not of each consumer: the library is what
    # reads the catalog, and the catalog revision is part of what
    # `reprobuild.lib` means, so consumers inherit one pin through the one
    # reprobuild pin they already have (devops-modules -> reprobuild), and
    # `follows` it only to test a catalog change. It is not a second
    # reprobuild pin -- the catalog is a separate repository, which pins no
    # reprobuild in any flake (it has no flake.nix). `flake = false`: only the
    # published JSON is read, nothing is built from it. Because the catalog has
    # no flake.nix, `.envrc`'s auto-override arm does not reach a
    # `../reprobuild-nix-packages` sibling (declared in
    # scripts/dev-shell-pinned-siblings.tsv); try a catalog change with
    # `--override-input reprobuild-nix-packages-src git+file:<checkout>`.
    # Move the pin when the catalog's records change.
    reprobuild-nix-packages-src = {
      url = "github:metacraft-labs/reprobuild-nix-packages/2b3babd872d4679a1a62d50c67136a80952a2ff0";
      flake = false;
    };

    # The Homebrew contribution catalog `reprobuild.lib.brewRealizationOf`
    # reads (milestone GM5b): which Homebrew cask or formula installs a
    # canonical package, for hosts whose Home Manager still installs macOS
    # applications through Homebrew, and the reverse map the equivalence
    # report needs. Same arrangement as `reprobuild-nix-packages-src` above,
    # for the same reasons: the library's pin, inherited by consumers through
    # their one reprobuild pin; `flake = false` (only the published
    # `provisioning-contributions.json` is read); the catalog is flake-free,
    # so a sibling checkout is tried with `--override-input
    # reprobuild-brew-packages-src git+file:<checkout>` (declared in
    # scripts/dev-shell-pinned-siblings.tsv). Reprobuild never realizes a
    # Homebrew record (Provisioning-Contributions.md §"Homebrew bridge
    # records"). Move the pin when the catalog's records change.
    reprobuild-brew-packages-src = {
      url = "github:metacraft-labs/reprobuild-brew-packages/a243977cddfba2bd66b075cc1186493f9baa2434";
      flake = false;
    };
  };

  outputs =
    inputs@{
      flake-parts,
      git-hooks,
      nimcrypto-src,
      bearssl-src,
      nim-stackable-hooks-src,
      reprobuild-ct-test-runner-src,
      reprobuild-test-adapters-src,
      test-certificates-tools-src,
      codetracer-src,
      runquota-src,
      io-mon-src,
      nim-shm-gset-src,
      nim-cli-spec-src,
      nim-entrypoints-src,
      nim-exec-protocols-src,
      nim-confutils-src,
      nim-fork-src,
      nim-csources-src,
      metacraft-github-actions,
      nim-stew-src,
      nim-results-src,
      nim-checksums-src,
      nim-nimony-src,
      reprobuild-nix-packages-src,
      reprobuild-brew-packages-src,
      bundlers,
      ...
    }:
    let
      # The CodeTracer source and the trace-format source it compiles with.
      # See ``codetracer-src`` in ``inputs`` and nix/codetracer-pin.nix: the
      # pinned revision unless ``codetracer-src`` is overridden (it then no
      # longer is the pin set it ``follows``), and in both cases the
      # trace-format revision that CodeTracer source's ``repro.lock`` names.
      codetracerPin = import ./nix/codetracer-pin.nix metacraft-github-actions.pins;
      codetracerOverridden = codetracer-src.outPath != metacraft-github-actions.outPath;
      codetracerSrc = if codetracerOverridden then codetracer-src else codetracerPin.codetracer;
      ctTraceFormatSrc =
        if codetracerOverridden then
          codetracerPin.traceFormatOf codetracer-src
        else
          codetracerPin.traceFormat;

      # The Nix helper library (milestone GM5; docs/users/content/reference/nix-library.md),
      # exported as `lib` and tested by the `lib-*` checks below.
      # System-independent: the IFD derivation of `readIntent` is built for
      # whichever system the CALLER names as the evaluator (`buildSystem`),
      # with that system's nixpkgs and `packages.<system>.repro`.
      reprobuildLibFor =
        catalogs:
        import ./nix/lib {
          inherit catalogs;
          pkgsFor = system: inputs.nixpkgs.legacyPackages.${system};
          reproFor = system: inputs.self.packages.${system}.repro;
        };
      nixCatalog = {
        name = "reprobuild-nix-packages";
        records = "${reprobuild-nix-packages-src}/provisioning-contributions.json";
      };
      reprobuildLib = reprobuildLibFor [
        nixCatalog
        {
          name = "reprobuild-brew-packages";
          records = "${reprobuild-brew-packages-src}/provisioning-contributions.json";
        }
      ];
      intentHomeManagerModule = import ./nix/modules/home-manager-intent.nix { inherit reprobuildLib; };
      # The same module over the Nix catalog plus a fixture Homebrew catalog
      # whose records claim packages of the neutral export fixture
      # (tests/fixtures/brew-catalog), so `lib-home-manager` sees the module's
      # DEFAULT `homebrew.realizationOf` hook move them into the token lists.
      brewFixtureHomeManagerModule = import ./nix/modules/home-manager-intent.nix {
        reprobuildLib = reprobuildLibFor [
          nixCatalog
          {
            name = "gm5b-brew-fixture";
            records = ./tests/fixtures/brew-catalog/provisioning-contributions.json;
          }
        ];
      };
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      # No x86_64-darwin: the pinned nixpkgs (26.11) dropped it, so no package,
      # dev shell or check can be built or even evaluated there ("Nixpkgs 26.11
      # has dropped support for x86_64-darwin";
      # https://nixos.org/manual/nixpkgs/unstable/release-notes#x86_64-darwin-26.11),
      # and the macOS fleet is Apple-silicon only. Profiles may still TARGET
      # x86_64-darwin: the Nix helper library (nix/lib/platforms.nix) and
      # `repro home export --target` describe it without nixpkgs.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      # ── Distribution-And-Packaging M4 (§9): module exports ──────────────────
      #
      # The NixOS / nix-darwin / home-manager modules that configure reprobuild
      # are DEFINED here, in `nix/modules/`, and exported from this flake. They
      # used to live only in `metacraft-labs/nixos-modules`
      # (`modules/mcl-reprobuild`, `modules/mcl-repro-binary-cache`), which meant
      # an external Nix user could get the PACKAGE from this flake but had to
      # take a dependency on our org's module repo to get the SERVICES.
      #
      # nixos-modules now re-exports these; it holds no copy of the option
      # schema, the caches.conf renderer, or the unit wiring. That direction —
      # reprobuild owns, nixos-modules re-exports — is what keeps the two from
      # drifting, and it is the direction the input graph already allows:
      # nixos-modules pins `reprobuild`, so reprobuild must not need
      # nixos-modules for its modules. (It keeps a `nixos-modules` input for
      # `nixpkgs.follows` only, which is a lock-time pin and not an import.)
      #
      # `inputs.self.packages.<system>` is the module's default package. This is
      # a self-reference through the flake's own outputs, which is lazy and fine
      # so long as nothing inside `perSystem` forces `flake.*` — see the note in
      # nix/modules/reprobuild.nix about the perSystem->flake->perSystem cycle.
      flake =
        let
          reprobuildModules = import ./nix/modules/reprobuild.nix {
            defaultPackageFor = system: inputs.self.packages.${system}.reprobuild;
          };
          reproBinaryCacheModule = import ./nix/modules/repro-binary-cache.nix {
            defaultPackageFor = system: inputs.self.packages.${system}.repro-binary-cache;
          };
        in
        {
          lib = reprobuildLib;

          nixosModules = {
            reprobuild = reprobuildModules.nixos;
            repro-binary-cache = reproBinaryCacheModule;
            # Opt-in compatibility with the historical `programs.reprobuild`
            # option path. External consumers never need it; the metacraft-labs
            # fleet imports it alongside the canonical module so already-deployed
            # `programs.reprobuild.* = …` configuration keeps evaluating.
            reprobuild-legacy-option-names = reprobuildModules.legacyOptionNames;
            default = reprobuildModules.nixos;
          };

          darwinModules = {
            reprobuild = reprobuildModules.darwin;
            reprobuild-legacy-option-names = reprobuildModules.legacyOptionNames;
            default = reprobuildModules.darwin;
          };

          homeManagerModules = {
            # Applies a profile's evaluated intent (`repro home export`)
            # through Home Manager, one category at a time.
            intent = intentHomeManagerModule;
            reprobuild = reprobuildModules.homeManager;
            reprobuild-legacy-option-names = reprobuildModules.legacyOptionNames;
            default = reprobuildModules.homeManager;
          };
        };

      perSystem =
        { pkgs, system, ... }:
        let
          # The `version = "..."` line of a reprobuild.nimble (this tree's, and
          # in `nixpkgs-package-src-sync` the one of package.nix's `src`).
          nimbleVersionOf =
            nimbleFile:
            let
              versionMatches = builtins.filter (match: match != null) (
                map (line: builtins.match ''version = "([^"]+)"'' line) (
                  pkgs.lib.splitString "\n" (builtins.readFile nimbleFile)
                )
              );
            in
            builtins.elemAt (builtins.head versionMatches) 0;
          version = nimbleVersionOf ./reprobuild.nimble;
          # libblake3 has split `out`/`dev` outputs (dev has include/blake3.h,
          # out has lib/libblake3.so). config.nims's prefix-lookup expects a
          # single tree containing both, so they are joined with symlinkJoin —
          # ONCE, in the package derivation, and read back here through
          # `passthru`. The dev shell, the pre-commit hooks and the packaged
          # runtime-compile check all need the same prefix the package was built
          # against, and a second symlinkJoin spelled out here is exactly how
          # they would come to differ.
          blake3Prefix = reprobuild.blake3Prefix;
          # The reprobuild Nim toolchain: the metacraft-labs/nim fork (Nim 2.3.1
          # devel), built from source. Used everywhere the flake previously used
          # `pkgs.nim2` (nixpkgs nim-unwrapped-2.2.4).
          #
          # The derivation lives in the NIXPKGS-FORMAT package directory and is
          # `callPackage`d from here with this flake's source inputs overriding
          # its `fetchFromGitHub` defaults. One derivation serves both entry
          # points: `nix build .#nim-fork` here, and the nixpkgs fork's
          # `pkgs/by-name/re/reprobuild/nim-fork.nix` there. There is no second
          # copy of the bootstrap to drift against.
          nimFork = pkgs.callPackage ./nix/pkgs/by-name/re/reprobuild/nim-fork.nix {
            forkSrc = nim-fork-src;
            csourcesSrc = nim-csources-src;
            # The PINNED trace-format source, even when ``codetracer-src`` is
            # overridden: the compiler vendors it, and following an override
            # would rebuild the compiler whenever a ``../codetracer`` sibling's
            # repro.lock names another trace-format revision. The override
            # governs the CodeTracer sources compiled below, not the toolchain.
            traceFormatSrc = codetracerPin.traceFormat;
            stewSrc = nim-stew-src;
            resultsSrc = nim-results-src;
            checksumsSrc = nim-checksums-src;
            nimonySrc = nim-nimony-src;
          };
          # CodeTracer's top-level ct entry point imports the span-stream
          # writer, and the derivation fails Nix EVALUATION if a future pin
          # regression silently points at a pre-span trace-format tree
          # (otherwise the first symptom is a slow, opaque native compile
          # failure). The guard and the `/src` suffix are stated ONCE, in
          # package.nix, and read back here through `passthru` so the dev shell
          # and the packaged-runtime-compile table cannot end up pointing at a
          # different tree than the package was built against.
          codeTracerTraceFormatNimSrc = reprobuild.codeTracerTraceFormatNimSrc;

          # SIBLING SOURCE VARIABLES NAME THE CHECKOUT, NOT ITS STORE COPY.
          #
          # The attributes of `devShells.default` below export each sibling
          # source as `${<input>}/src`, a CONTENT-HASHED store path. These
          # variables reach every compile: `repro.nim` puts them on each test
          # compile's `--path:` and declared environment (the weak
          # fingerprint), and `config.nims` reads them in every compile. So
          # any change to that store path — a commit to an overridden sibling,
          # or a `flake.lock` bump that moves the pin — made all ~1,866
          # `.#test-builds` compiles miss, including those that never import
          # the sibling (reprobuild-specs issue
          # 2026-09-24-sibling-bump-invalidates-every-test-compile).
          #
          # The shell hook re-points the variable at the sibling checkout
          # `../<input without -src>` — a path that is the same at every
          # revision — and `repro.nim` spells it relative to the repository
          # (`../io-mon/src`) on command lines. What a sibling change then
          # invalidates is decided by what each compile actually read from it.
          #
          # THE CONDITION IS "THE CHECKOUT HOLDS WHAT THE INPUT HOLDS", in
          # either of the two ways nix can tell us:
          #
          #   * the input has a clean `rev` (the pinned revision, or a clean
          #     checkout given as an override): the checkout's HEAD is that
          #     revision AND the checkout has no uncommitted or untracked
          #     changes. At the pin OR off it — the pin is not consulted, so a
          #     lock bump that moves the pin does not move the spelling. A
          #     checkout that is dirty here keeps the store path: without an
          #     override the input is the PINNED content, and with a clean
          #     override the dirt arrived after the shell was evaluated, so in
          #     both cases the working tree is not what the input holds.
          #   * the input has a `dirtyRev` (`<rev>-dirty`): it IS a dirty
          #     checkout given as an override, and nix copied its working tree,
          #     dirt included. The checkout's HEAD must be `<rev>`; its dirt is
          #     the content the input already carries.
          #
          # Anything else — no checkout at `../<name>` (CI), a checkout at
          # another revision with no override, an override from elsewhere —
          # keeps the store path, which is stable per pin.
          siblingCheckoutSources =
            let
              rowOf = source: var: name: sub: {
                inherit var name sub;
                rev = source.rev or "";
                dirtyRev = source.dirtyRev or "";
              };
              row = var: name: rowOf inputs.${name} var name;
            in
            [
              (row "IO_MON_SRC" "io-mon-src" "/src")
              (row "RUNQUOTA_SRC" "runquota-src" "")
              (row "STACKABLE_HOOKS_SRC" "nim-stackable-hooks-src" "/src")
              (row "SHM_GSET_SRC" "nim-shm-gset-src" "/src")
              (row "CLI_SPEC_SRC" "nim-cli-spec-src" "/src")
              (row "ENTRYPOINTS_SRC" "nim-entrypoints-src" "/src")
              (row "EXEC_PROTOCOLS_SRC" "nim-exec-protocols-src" "/src")
              (row "CONFUTILS_SRC" "nim-confutils-src" "")
              (row "REPRO_CT_TEST_RUNNER_SRC" "reprobuild-ct-test-runner-src" "")
              (row "REPRO_TEST_ADAPTERS_SRC" "reprobuild-test-adapters-src" "/src")
              (row "TEST_CERTIFICATES_TOOLS_SRC" "test-certificates-tools-src" "/src")
              # Not the input's own rev: un-overridden, ``codetracer-src`` is
              # the pin set it follows. ``codetracerSrc`` is the pinned tree or
              # the override, whichever the shell was built from.
              (rowOf codetracerSrc "CODETRACER_PINNED_SRC" "codetracer-src" "/src")
            ];
          siblingCheckoutSourcesHook = ''
            _repro_sib_top="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || true)"
            if [ -n "$_repro_sib_top" ]; then
              _repro_sib_ws="$(cd "$_repro_sib_top/.." && pwd -P)"
              _repro_sib_rebind() {
                # $1 variable, $2 input, $3 suffix, $4 clean rev, $5 dirty rev
                local want dirty_ok dir head
                if [ -n "$4" ]; then
                  want="$4"; dirty_ok=0
                elif [ -n "$5" ]; then
                  want="''${5%-dirty}"; dirty_ok=1
                else
                  return 0
                fi
                dir="$_repro_sib_ws/''${2%-src}"
                [ -e "$dir/.git" ] && [ -d "$dir$3" ] || return 0
                head="$(${pkgs.git}/bin/git -C "$dir" rev-parse HEAD 2>/dev/null)" || return 0
                [ "$head" = "$want" ] || return 0
                if [ "$dirty_ok" = 0 ] && \
                    [ -n "$(${pkgs.git}/bin/git -C "$dir" status --porcelain 2>/dev/null)" ]; then
                  return 0
                fi
                export "$1=$dir$3"
              }
          ''
          + pkgs.lib.concatMapStrings (r: ''
            _repro_sib_rebind ${r.var} ${r.name} "${r.sub}" "${r.rev}" "${r.dirtyRev}"
          '') siblingCheckoutSources
          + ''
              unset -f _repro_sib_rebind
              unset _repro_sib_ws
            fi
            unset _repro_sib_top
          '';
          # The RunQuota daemon (and CLI), built from the ``runquota-src``
          # input — the same source the reprobuild client compiles against
          # (``RUNQUOTA_SRC``). Putting this on the dev-shell PATH means the
          # auto-started ``runquotad`` tracks the pinned/overridable source
          # rather than a separately-installed binary, so
          # ``--override-input runquota-src path:../runquota`` yields a daemon
          # built from the local sibling — no ``RUNQUOTAD_BIN`` and no push
          # needed to iterate.
          #
          # RUNQUOTA'S OWN PACKAGE, NOT A COPY OF IT. This used to be a
          # hand-maintained ``mkDerivation`` that re-ran runquota's
          # ``scripts/build_apps.sh`` here — a mirror of runquota's
          # ``packages.default``, and mirrors rot. runquota's binaries have a
          # dependency closure that reprobuild does not share: M13b's published
          # aggregate table made ``runquota_daemon`` / ``runquota_cli_support``
          # import ``shm_lease/*`` from ``nim-shm-lease``, wired through
          # ``SHM_LEASE_SRC`` in runquota's own dev shell and package
          # derivation. The mirror had no such wiring, so bumping the pin to a
          # post-M13b revision broke every ``nix develop`` here with
          # ``cannot open file: shm_lease/anchor`` — in a module reprobuild
          # never imports. Delegating to ``packages.default`` means this flake
          # states no opinion about runquota's dependencies, now or next time.
          runquotaTools = runquota-src.packages.${system}.default;
          # Build CodeTracer's standalone cross-language test driver ``ct-test``
          # from ``codetracerSrc`` (the CodeTracer pin, or the ``codetracer-src``
          # override) and put it on the dev-shell PATH. Same shape and same
          # motivation as ``runquotaTools`` above: the tool
          # tracks a pinned, overridable source rather than a hand-built binary
          # in someone's sibling checkout, so
          # ``--override-input codetracer-src path:../codetracer`` (which the
          # ``.envrc`` auto-override does for you when the sibling exists)
          # yields a ``ct-test`` built from the local tree with no push.
          #
          # Dependency surface: ``ct-test`` compiles from ``src/ct_test/**``,
          # the Nim stdlib, runquota's ``runquota_process`` / ``runquota_core`` /
          # ``runquota_host*`` packages, and ``results`` (native_readfiles.nim).
          # No CodeTracer vendored ``libs/`` tree, Electron/frontend stack,
          # db-backend, io-mon or codetracer-trace-format-nim is needed. The
          # submodule-less source input therefore suffices when these explicit
          # source paths are provided: CodeTracer's config.nims files read
          # RUNQUOTA_SRC and CODETRACER_RESULTS_SRC. The latter selects results
          # >= 0.5 without the compiler injecting its private dist/ libraries
          # into every compile or discovering an operator's nimble packages.
          ctTestTools = pkgs.stdenv.mkDerivation {
            pname = "ct-test";
            version = "0.1.0";
            src = codetracerSrc;
            strictDeps = true;
            dontConfigure = true;
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              nimFork
            ];
            RUNQUOTA_SRC = runquota-src;
            CODETRACER_RESULTS_SRC = nim-results-src;
            # THE WHOLE SET codetracer's own ``ct-test`` build seeds, not a
            # subset of it. ``src/ct_test``'s closure reaches four more sibling
            # Nim packages than the two above, and codetracer's
            # ``config.nims`` resolves every one of them through
            # ``addPathIfDir`` — which, by design, adds nothing and says
            # nothing when the variable is unset. The compile therefore does
            # not fail at the seam; it fails minutes later naming a MODULE:
            # with ``IO_MON_SRC`` absent this derivation died on
            # ``src/ct_test/incremental/io_mon_capture.nim(83, 14) Error:
            # cannot open file: io_mon/depfile`` (measured 2026-11-03 against
            # CodeTracer 008950fa91), and the named file exists in
            # every candidate io-mon revision — so the error points at the one
            # thing that was never wrong. The rule that keeps this from
            # recurring is to mirror the owning repo's seeding
            # (codetracer ``nix/packages/default.nix``, the ``ct-test``
            # buildPhase) rather than to add variables one compile error at a
            # time.
            IO_MON_SRC = "${io-mon-src}/src";
            CODETRACER_TRACE_FORMAT_NIM_SRC = "${ctTraceFormatSrc}/src";
            NIM_STACKABLE_HOOKS_SRC = "${nim-stackable-hooks-src}/src";
            TEST_CERTIFICATES_TOOLS_SRC = "${test-certificates-tools-src}/src";
            # The compile is spelled out here rather than delegated to a script
            # in the codetracer checkout (which is how ``runquotaTools`` calls
            # ``scripts/build_apps.sh``) for one concrete reason: codetracer has
            # no such script, and adding one would make this derivation
            # unbuildable at the pinned revision until that script is pushed —
            # i.e. an override-free ``nix develop`` would break.
            #
            # That self-containment does NOT make this input pinnable to any
            # codetracer revision carrying ``src/ct_test``, which is what this
            # comment claimed until 2026-11-05. It is pinnable to a revision
            # whose ``src/ct_test`` closure needs no sibling source path beyond
            # the ones seeded above — a condition this file has to keep in step
            # with the pin by hand, and which it had already fallen out of.
            #
            # It intentionally mirrors the ``ct-test`` target in codetracer's
            # ``repro.nim``, which stays the graph's declaration of this binary.
            # The two are not flag-identical — the graph target additionally
            # asks for debug info, line/stack traces and bound checks, and this
            # one does not — so treat the graph as authoritative for the shipped
            # product and this as the dev-shell convenience build.
            #
            # They do agree on the one flag that changes what the binary can do:
            # ``--mm:orc``. It is spelled out below rather than left to the
            # compiler's default because ``test run`` drives a worker pool whose
            # threads share the discovered sequences, which refc's per-thread
            # heaps cannot support; a refc build of these sources therefore
            # either refuses ``run`` outright (newer sources, which carry an
            # explicit guard) or crashes in the worker loop (older ones). Either
            # way, silently inheriting a changed default would turn this from a
            # runner into a discover-only tool, so the flag is stated.
            buildPhase = ''
              runHook preBuild
              mkdir -p build/bin build/nimcache
              nim c \
                --parallelBuild:"''${NIX_BUILD_CORES:-0}" \
                --threads:on \
                --mm:orc \
                --nimcache:build/nimcache/ct-test \
                --out:build/bin/ct-test \
                src/ct_test/ct_test.nim
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/bin"
              install -m755 build/bin/ct-test "$out/bin/ct-test"
              runHook postInstall
            '';
          };
          pre-commit-check = git-hooks.lib.${system}.run {
            src = ./.;
            hooks.just-lint = {
              enable = true;
              name = "just lint";
              # The tool list is the hook's CONTRACT, not a convenience: a
              # commit-time gate that reaches past it into the ambient PATH
              # passes or fails depending on which shell the contributor
              # happened to commit from. `just lint` grew a workflow check
              # (actionlint, which shells out to shellcheck) and a suite
              # case-count check (python3) without them being declared here,
              # so committing from anywhere but the dev shell failed with
              # "actionlint not found on PATH" on an unmodified checkout.
              # Everything `just lint` runs must be named below.
              entry = "${pkgs.writeShellScript "reprobuild-just-lint" ''
                export PATH=${
                  pkgs.lib.makeBinPath [
                    pkgs.actionlint
                    pkgs.bash
                    pkgs.coreutils
                    pkgs.gnugrep
                    # The text tools every check here scans with. They were
                    # absent, and absence did not present as absence: with
                    # only this PATH, `check_dev_shell_env.sh` reported nine
                    # failures — no parseable flake input, and five declared
                    # rows excusing inputs "flake.nix does not declare" —
                    # because `awk` and `sed` were not there to parse either
                    # file. Nothing in that report was true and nothing in it
                    # could be fixed by editing the repository. `find` is the
                    # quieter one: without it the override-source fingerprint
                    # falls back to `mtime:none` for any source that is not a
                    # git checkout, which never drifts and so never fails.
                    # coreutils supplies neither `awk`, `sed`, nor `find`.
                    pkgs.gawk
                    # The constructor regression generates real config.status
                    # scripts, then runs them with a closed action PATH.
                    pkgs.autoconf
                    pkgs.gnused
                    pkgs.findutils
                    pkgs.just
                    pkgs.python3
                    pkgs.shellcheck
                    # `check_dev_shell_env.sh`'s one-glibc check reads ELF
                    # headers: `patchelf` for PT_INTERP and DT_RUNPATH,
                    # `readelf` (binutils, last in this list) for the
                    # `.gnu.version_d` / `.gnu.version_r` tables. It REFUSES
                    # rather than skips when they are absent — an environment
                    # that injects loader state but cannot be inspected is the
                    # state the check exists for — so they are part of this
                    # hook's contract, not something to find on the ambient
                    # PATH.
                    pkgs.patchelf
                    # …and git, for the same reason: the check asks whether
                    # the git this environment resolves runs on the same glibc
                    # as the libraries it injects. Left to the ambient PATH,
                    # that question would be answered by whichever git the
                    # contributor's profile happens to carry, and the hook
                    # would pass or fail on something the repository does not
                    # control.
                    pkgs.git
                    nimFork
                    # LAST on purpose. binutils is here only for `readelf`,
                    # but it also ships `ld` / `as` / `ar` / `nm`, and this
                    # list is prepended to PATH. Ahead of `nimFork` it would
                    # shadow the toolchain any future compiling step in
                    # `just lint` resolves; behind it, `readelf` is still
                    # found (nothing else in the list provides one) and
                    # nothing else moves.
                    pkgs.binutils
                  ]
                }:$PATH
                export BLAKE3_PREFIX=${blake3Prefix}
                export NIMCRYPTO_SRC=${nimcrypto-src}
                export BEARSSL_SRC=${bearssl-src}
                export STACKABLE_HOOKS_SRC=${nim-stackable-hooks-src}/src
                export CODETRACER_TRACE_FORMAT_NIM_SRC=${codeTracerTraceFormatNimSrc}
                export IO_MON_SRC=${io-mon-src}/src
                export SHM_GSET_SRC=${nim-shm-gset-src}/src
                export CLI_SPEC_SRC=${nim-cli-spec-src}/src
                export ENTRYPOINTS_SRC=${nim-entrypoints-src}/src
                export EXEC_PROTOCOLS_SRC=${nim-exec-protocols-src}/src
                export CONFUTILS_SRC=${nim-confutils-src}
                ${pkgs.lib.optionalString pkgs.stdenv.isLinux "export REPRO_LINUX_UAPI_INCLUDE=${pkgs.linuxHeaders}/include"}
                ${pkgs.lib.optionalString pkgs.stdenv.isLinux "export REPRO_SYSTEMD_ANALYZE=${pkgs.systemd}/bin/systemd-analyze"}
                export CODETRACER_PINNED_SRC=${codetracerSrc}/src
                export REPRO_CT_TEST_RUNNER_SRC=${reprobuild-ct-test-runner-src}
                export REPRO_TEST_ADAPTERS_SRC=${reprobuild-test-adapters-src}/src
                export TEST_CERTIFICATES_TOOLS_SRC=${test-certificates-tools-src}/src
                export REPROBUILD_USE_SYSTEM_HASH_LIBS=1
                export RUNQUOTA_SRC=${runquota-src}
                export XXHASH_PREFIX=${pkgs.xxHash}
                exec ${pkgs.just}/bin/just lint
              ''}";
              language = "system";
              pass_filenames = false;
            };
            # The suite case-count baseline gate, at the PUSH boundary.
            #
            # NOT what a checkout runs at the push: this git-hooks.nix set is
            # evaluated by `nix flake check` and never installed. The push-time
            # hook is the `suite-description` hook of the committed
            # .pre-commit-config.yaml (scripts/pre_push_suite_checks.sh), which
            # the shellHook below installs. While this declaration was the only
            # one, no push ran the check, and commits that added test cases
            # without regenerating reached `agents` (2026-11-26, 2026-11-27).
            #
            # `just lint` already runs this check, but `just lint` is a
            # multi-minute whole-tree compile, so it sits at the pre-commit
            # stage where it is routinely bypassed -- and in CI it only
            # answers after the commit has already reached the branch. A
            # stale baseline therefore reached `dev` twice, and each
            # subsequent branch had to carry someone else's regeneration.
            #
            # This hook is a source scan: no compiler, no built binaries,
            # ~5s on the full tree. That is what makes it affordable at
            # every push, and an affordable gate is one nobody has a reason
            # to bypass.
            hooks.suite-case-counts = {
              enable = true;
              name = "suite case-count baseline";
              stages = [ "pre-push" ];
              entry = "${pkgs.writeShellScript "reprobuild-check-suite-case-counts" ''
                export PATH=${
                  pkgs.lib.makeBinPath [
                    pkgs.bash
                    pkgs.coreutils
                    pkgs.git
                    pkgs.gnugrep
                    pkgs.python3
                  ]
                }:$PATH
                exec ${pkgs.bash}/bin/bash scripts/check_suite_case_counts.sh
              ''}";
              language = "system";
              pass_filenames = false;
              always_run = true;
            };
            # The vacuous-case gate, at the same PUSH boundary and for the
            # same reasons as the case-count baseline above.
            #
            # A test case whose only assertion is `check true` reports [OK]
            # and increments the pass count, so it is invisible to every
            # downstream signal -- the suite, the summary, the coverage
            # numbers. It is strictly worse than a skip, which this repo
            # already refuses, because a skip is at least counted. Running
            # the suite cannot find one; only a source scan can, and this
            # one costs seconds.
            hooks.vacuous-test-cases = {
              enable = true;
              name = "no test case asserts only `check true`";
              stages = [ "pre-push" ];
              entry = "${pkgs.writeShellScript "reprobuild-check-vacuous-test-cases" ''
                export PATH=${
                  pkgs.lib.makeBinPath [
                    pkgs.bash
                    pkgs.coreutils
                    pkgs.git
                    pkgs.gnugrep
                    pkgs.python3
                  ]
                }:$PATH
                exec ${pkgs.python3}/bin/python3 scripts/check_vacuous_test_cases.py
              ''}";
              language = "system";
              pass_filenames = false;
              always_run = true;
            };
          };
          reprobuildSource = ./.;
          # ── The reprobuild package ────────────────────────────────────────
          #
          # The derivation is DEFINED ONCE, in nixpkgs `pkgs/by-name/` form at
          # nix/pkgs/by-name/re/reprobuild/package.nix, and `callPackage`d here
          # with this flake's inputs overriding its `fetchFromGitHub` defaults.
          # That is what makes `--override-input io-mon-src path:../io-mon` (and
          # the `.envrc` sibling auto-overrides) still work while the very same
          # file, copied verbatim into metacraft-labs/nixpkgs, builds with no
          # flake plumbing at all.
          #
          # It replaced a hand-maintained second copy of this derivation that
          # sat alongside the flake's. The copies HAD drifted: the nixpkgs one
          # was still on version 0.1.0, used `nim2` instead of the fork, pinned
          # `rev = "main"` (a retired branch — and a moving ref inside a
          # fixed-output fetch), and named three of the thirteen source inputs
          # the build actually needs. Two derivations for one package do not
          # stay in step; one derivation with overridable source arguments does,
          # by construction.
          #
          # `version` is parsed from reprobuild.nimble here and passed in.
          # package.nix cannot parse it itself — reading `${src}/…` would be
          # import-from-derivation, which nixpkgs forbids — so it carries a
          # literal default, and `checks.nixpkgs-package-version-sync` fails if
          # that literal and the manifest disagree.
          #
          # `xxhash` is passed explicitly because nixpkgs renamed the attribute:
          # this flake's nixpkgs pin still spells it `xxHash`, while current
          # nixpkgs (and the fork) spell it `xxhash`. package.nix names the
          # current spelling, as an upstream submission must.
          reprobuild =
            (pkgs.callPackage ./nix/pkgs/by-name/re/reprobuild/package.nix {
              inherit nimFork;
              xxhash = pkgs.xxHash;
              nimcryptoSrc = nimcrypto-src;
              bearsslSrc = bearssl-src;
              stackableHooksSrc = nim-stackable-hooks-src;
              macosTools =
                if pkgs.stdenv.isDarwin then
                  inputs.stackable-hooks-macos-tools.packages.${system}.default
                else
                  null;
              inherit ctTraceFormatSrc;
              ioMonSrc = io-mon-src;
              shmGsetSrc = nim-shm-gset-src;
              # The `src` snapshot of package.nix still carries it; this tree
              # imports nothing from it (see the argument there).
              shmQueueSrc = null;
              cliSpecSrc = nim-cli-spec-src;
              entrypointsSrc = nim-entrypoints-src;
              execProtocolsSrc = nim-exec-protocols-src;
              confutilsSrc = nim-confutils-src;
              inherit codetracerSrc;
              ctTestRunnerSrc = reprobuild-ct-test-runner-src;
              testAdaptersSrc = reprobuild-test-adapters-src;
              testCertificatesToolsSrc = test-certificates-tools-src;
              runquotaSrc = runquota-src;
              inherit runquotaTools;
            }).overrideAttrs
              (old: {
                # `src` and `version` go through overrideAttrs, not through
                # callPackage arguments: callPackage fills an argument from the
                # package set whenever the set has that name, and nixpkgs has a
                # `src` attribute, so a `src ? …` argument is unusable. See the
                # note at the top of package.nix.
                inherit version;
                src = reprobuildSource;
                # The commit the binaries are built from, embedded as
                # `ReprobuildSourceRevision` by scripts/build_apps.sh, which
                # asks scripts/source_revision.sh (the one derivation; the
                # variable wins over git there). The sandbox has no .git, so
                # the flake supplies it; a dirty tree reports `dirtyRev`
                # (`<sha>-dirty`).
                env = old.env // {
                  REPROBUILD_SOURCE_REVISION = inputs.self.rev or inputs.self.dirtyRev or "";
                };
              });
          # Read back from the package so the dev shell, the pre-commit hooks
          # and the packaged runtime-compile check all use the same library set
          # the package itself was fixed up against.
          runtimeLibraries = reprobuild.runtimeLibraries;
          runtimeLibraryPath = reprobuild.runtimeLibraryPath;
          reprobuildClosure = pkgs.closureInfo {
            rootPaths = [ reprobuild ];
          };
          packagedRuntimeCompileCheck =
            pkgs.runCommand "reprobuild-packaged-runtime-compile"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.findutils
                  pkgs.gcc
                  pkgs.gnugrep
                ]
                ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.patchelf ]
                ++ pkgs.lib.optionals pkgs.stdenv.isDarwin [
                  pkgs.binutils
                  pkgs.cctools
                ];
              }
              ''
                                    export HOME="$TMPDIR/home"
                                    export TMPDIR="$TMPDIR/tmp"
                                    mkdir -p "$HOME" "$TMPDIR" "$TMPDIR/direct/project"

                                    daemonEndpoint="$TMPDIR/packaged-repro-daemon.sock"
                                    daemonState="$TMPDIR/packaged-daemon-state"
                                    daemonRuntime="$TMPDIR/packaged-daemon-runtime"
                                    runtimePath=${
                                      pkgs.lib.makeBinPath [
                                        pkgs.bash
                                        pkgs.coreutils
                                        pkgs.gcc
                                        pkgs.gnugrep
                                      ]
                                    }

                                    runDaemonControl() {
                                      ${pkgs.coreutils}/bin/env -i \
                                        HOME="$HOME" TMPDIR="$TMPDIR" PATH="$runtimePath" \
                                        REPRO_DAEMON_RUNTIME_DIR="$daemonRuntime" \
                                        ${reprobuild}/bin/repro daemon "$1" \
                                          --endpoint "$daemonEndpoint" \
                                          --state-dir "$daemonState" \
                                          --log "$daemonState/logs/repro-daemon.log"
                                    }
                                    cleanupDaemon() {
                                      runDaemonControl stop >/dev/null 2>&1 || true
                                      rm -f "$daemonEndpoint"
                                    }
                                    showFailureLogs() {
                                      status=$?
                                      for log in \
                                        "$TMPDIR/direct-build.log" \
                                        "$TMPDIR/daemon-build.log" \
                                        "$TMPDIR/daemon-status.log" \
                                        "$TMPDIR/explicit-override.log"; do
                                        if test -f "$log"; then
                                          echo "--- tail of $log ---" >&2
                                          tail -n 200 "$log" >&2
                                        fi
                                      done
                                      exit "$status"
                                    }
                                    trap cleanupDaemon EXIT
                                    trap showFailureLogs ERR
                                    # Let the ERR trap fire inside shell functions too: a
                                    # failed `test` in assertColdActionLog used to end the
                                    # build with no output at all.
                                    set -o errtrace

                                    assertColdActionLog() {
                                      log="$1"
                                      test "$(grep -Ec '^providerCompileAction: ' "$log")" -eq 1
                                      test "$(grep -Ec '^action: ' "$log")" -eq 3
                                      # The provider compile edge is consulted more than once
                                      # per invocation and only the LAST consultation is
                                      # logged; after a real compile that one reads
                                      # `asUpToDate ... reason=outputs-present`. Whether THIS
                                      # invocation compiled the provider is `compiled=`
                                      # (repro_cli_support `providerCompileInvocationSummary`),
                                      # so a cold build must say `compiled=true`.
                                      test "$(grep -Ec '^providerCompileAction: __repro_provider_compile status=(asSucceeded launched=true|asUpToDate launched=false .*reason=outputs-present) .*compiled=true( |$)' "$log")" -eq 1
                                      for actionName in build-dir compile-hello run-hello; do
                                        test "$(grep -Ec "^action: $actionName status=asSucceeded launched=true( |$)" "$log")" -eq 1
                                      done
                                      if grep -Eq '^action: .*status=(asFailed|asBlocked|asSkipped|asUpToDate|asCacheHit)' "$log" ||
                                        grep -Eq '^providerCompileAction: .*status=(asFailed|asBlocked|asSkipped|asCacheHit)' "$log"; then
                                        echo "cold package gate accepted a non-launched action" >&2
                                        return 1
                                      fi
                                    }

                                    # Every public entry point must be a wrapper paired with one
                                    # hidden target. Enumerate rather than hard-code the current
                                    # binaries so newly installed helpers (including scripts)
                                    # cannot bypass the packaged defaults.
                                    #
                                    # The one exception is the engine's graph helper image,
                                    # which only the engine runs (as the argv of its own
                                    # helper actions, where it ran its unwrapped image
                                    # before) and which package.nix leaves unwrapped on
                                    # purpose: it must be there, executable, and NOT wrapped.
                                    wrapperCount=0
                                    test -x ${reprobuild}/bin/reprobuild-helper
                                    test ! -e ${reprobuild}/bin/.reprobuild-helper-wrapped
                                    # The cargo shim is unwrapped too (package.nix says
                                    # why) and is installed as libexec/repro-cargo-shim/cargo.
                                    test -x ${reprobuild}/bin/repro-cargo-shim
                                    test ! -e ${reprobuild}/bin/.repro-cargo-shim-wrapped
                                    test -x ${reprobuild}/libexec/repro-cargo-shim/cargo
                                    for wrapper in ${reprobuild}/bin/*; do
                                      name=$(basename "$wrapper")
                                      test "$name" = reprobuild-helper && continue
                                      test "$name" = repro-cargo-shim && continue
                                      hidden=${reprobuild}/bin/.$name-wrapped
                                      if test ! -x "$wrapper"; then
                                        echo "unexpected non-executable bin artifact: $wrapper" >&2
                                        exit 1
                                      fi
                                      test -f "$hidden"
                                      grep -Fq "$hidden" "$wrapper"
                                      if grep -Eq 'LD_LIBRARY_PATH|DYLD_(LIBRARY_PATH|FALLBACK_LIBRARY_PATH)' "$wrapper"; then
                                        echo "loader search path leaked through wrapper: $wrapper" >&2
                                        exit 1
                                      fi
                                      while IFS='|' read -r variable expected; do
                                        grep -Fq "$variable" "$wrapper"
                                        grep -Fq "$expected" "$wrapper"
                                      done <<DEFAULTS
                REPROBUILD_RUNTIME_LIBRARY_PATH|${runtimeLibraryPath}
                REPROBUILD_SOURCE_ROOT|${reprobuildSource}
                BLAKE3_PREFIX|${blake3Prefix}
                NIMCRYPTO_SRC|${nimcrypto-src}
                BEARSSL_SRC|${bearssl-src}
                STACKABLE_HOOKS_SRC|${nim-stackable-hooks-src}/src
                REPRO_ENGINE_CODETRACER_TRACE_FORMAT_NIM_SRC|${codeTracerTraceFormatNimSrc}
                REPRO_ENGINE_IO_MON_SRC|${io-mon-src}/src
                REPRO_ENGINE_SHM_GSET_SRC|${nim-shm-gset-src}/src
                CLI_SPEC_SRC|${nim-cli-spec-src}/src
                ENTRYPOINTS_SRC|${nim-entrypoints-src}/src
                EXEC_PROTOCOLS_SRC|${nim-exec-protocols-src}/src
                CONFUTILS_SRC|${nim-confutils-src}
                CODETRACER_PINNED_SRC|${codetracerSrc}/src
                REPRO_CT_TEST_RUNNER_SRC|${reprobuild-ct-test-runner-src}
                REPRO_TEST_ADAPTERS_SRC|${reprobuild-test-adapters-src}/src
                REPRO_ENGINE_TEST_CERTIFICATES_TOOLS_SRC|${test-certificates-tools-src}/src
                REPROBUILD_USE_SYSTEM_HASH_LIBS|1
                RUNQUOTA_SRC|${runquota-src}
                RUNQUOTAD_BIN|${runquotaTools}/bin/runquotad
                RUNQUOTA_BIN|${runquotaTools}/bin/runquota
                SQLITE_PREFIX|${pkgs.sqlite.out}
                XXHASH_PREFIX|${pkgs.xxHash}
                CLINGO_PREFIX|${pkgs.clingo}
                REPRO_NIM_COMPILER|${nimFork}/bin/nim
                DEFAULTS
                                      wrapperCount=$((wrapperCount + 1))
                                    done
                                    test "$wrapperCount" -gt 0
                                    for hidden in ${reprobuild}/bin/.*-wrapped; do
                                      name=$(basename "$hidden")
                                      publicName=$(printf '%s' "$name" | sed -e 's/^\.//' -e 's/-wrapped$//')
                                      test -f "${reprobuild}/bin/$publicName"
                                    done

                                    ${pkgs.lib.optionalString pkgs.stdenv.isLinux ''
                                      # Every installed ELF role, including hidden wrapper
                                      # targets and .old libraries, carries all six package
                                      # runtime dirs as distinct DT_RPATH entries.
                                      elfCount=0
                                      for candidate in ${reprobuild}/bin/* ${reprobuild}/bin/.*-wrapped ${reprobuild}/lib/*; do
                                        if rpath=$(${pkgs.patchelf}/bin/patchelf --print-rpath "$candidate" 2>/dev/null); then
                                          elfCount=$((elfCount + 1))
                                          for requiredRpath in \
                                            ${blake3Prefix}/lib \
                                            ${pkgs.xxHash}/lib \
                                            ${pkgs.sqlite.out}/lib \
                                            ${pkgs.openssl.out}/lib \
                                            ${pkgs.zstd.out}/lib \
                                            ${pkgs.clingo}/lib; do
                                            case ":$rpath:" in
                                              *":$requiredRpath:"*) ;;
                                              *) echo "incomplete RPATH on $candidate: $rpath" >&2; exit 1 ;;
                                            esac
                                          done
                                        else
                                          case "$candidate" in
                                            ${reprobuild}/bin/.*-wrapped)
                                              # A wrapper target may be an interpreter
                                              # script (`reprobuild-nix-daemon` is Python):
                                              # it has no RPATH to carry, but its
                                              # interpreter must be an executable in the
                                              # store, never one found on the host.
                                              interpreter=$(head -n 1 "$candidate" | sed -n 's|^#! *\([^ ]*\).*|\1|p')
                                              case "$interpreter" in
                                                /nix/store/*)
                                                  if test ! -x "$interpreter"; then
                                                    echo "wrapper target's interpreter is not executable: $candidate -> $interpreter" >&2
                                                    exit 1
                                                  fi
                                                  ;;
                                                *)
                                                  echo "non-ELF wrapper target without a store interpreter: $candidate" >&2
                                                  exit 1
                                                  ;;
                                              esac
                                              ;;
                                            ${reprobuild}/lib/*)
                                              echo "non-ELF installed binary/library role: $candidate" >&2
                                              exit 1
                                              ;;
                                          esac
                                        fi
                                      done
                                      test "$elfCount" -gt 0
                                    ''}

                                    ${pkgs.lib.optionalString pkgs.stdenv.isDarwin ''
                                      # Use the same strict per-slice audit exercised by the
                                      # Linux-hosted behavioral fixture. It resolves dependency
                                      # tokens against each architecture's own LC_RPATH list and
                                      # verifies final arm signatures after postFixup mutation.
                                      # nixpkgs' sigtool only implements signing, so use Apple's
                                      # verifier explicitly rather than whichever `codesign`
                                      # happens to occur first on the build PATH.
                                      CODESIGN=/usr/bin/codesign \
                                        ${pkgs.bash}/bin/bash ${./scripts/audit_macho_runtime.sh} \
                                        ${reprobuild} \
                                        ${blake3Prefix}/lib \
                                        ${pkgs.xxHash}/lib \
                                        ${pkgs.sqlite.out}/lib \
                                        ${pkgs.openssl.out}/lib \
                                        ${pkgs.zstd.out}/lib \
                                        ${pkgs.clingo}/lib

                                      # Prove the installed program bytes contain the exact
                                      # LC_RPATH-aware dlopen names. The pure target helper tests
                                      # reject bare Darwin constants on Linux; the isolated runtime
                                      # exercises below then load clingo through the installed image.
                                      zstdLoaderCount=0
                                      clingoLoaderCount=0
                                      for candidate in ${reprobuild}/bin/.*-wrapped ${reprobuild}/lib/*; do
                                        if lipo -archs "$candidate" >/dev/null 2>&1; then
                                          # Nim's emitted string objects expose one printable
                                          # metadata byte (`@`) immediately before their text to
                                          # GNU strings. Remove that byte before comparing the
                                          # exact loader constant.
                                          loaderStrings=$(strings "$candidate" | sed -e 's/^@//')
                                          if grep -Fxq '@rpath/libzstd.1.dylib' <<< "$loaderStrings"; then
                                            zstdLoaderCount=$((zstdLoaderCount + 1))
                                          fi
                                          if grep -Fxq '@rpath/libclingo.dylib' <<< "$loaderStrings"; then
                                            clingoLoaderCount=$((clingoLoaderCount + 1))
                                          fi
                                          if grep -Fxq 'libzstd.1.dylib' <<< "$loaderStrings"; then
                                            echo "bare zstd Darwin loader name in $candidate" >&2
                                            exit 1
                                          fi
                                        fi
                                      done
                                      test "$zstdLoaderCount" -gt 0
                                      test "$clingoLoaderCount" -gt 0
                                    ''}

                                    cp -R ${./tests/fixtures/packaged-runtime-compile}/. \
                                      "$TMPDIR/direct/project/"
                                    chmod -R u+w "$TMPDIR/direct/project"

                                    # A source-looking sibling must not shadow the package's pinned
                                    # adapter. The file is intentionally uncompilable: reaching it
                                    # makes the positive real-execution gate fail hard.
                                    hostile="$TMPDIR/direct/reprobuild-test-adapters/src/repro_test_adapters"
                                    mkdir -p "$hostile"
                                    printf '%s\n' '{.error: "HOSTILE_SIBLING_ADAPTER_WAS_USED".}' \
                                      > "$hostile/test_runner.nim"

                                    # Direct cold build: env -i deliberately omits the source root
                                    # and every package prefix so the wrapper defaults are exercised.
                                    (
                                      cd "$TMPDIR/direct/project"
                                      ${pkgs.coreutils}/bin/env -i \
                                        HOME="$HOME" TMPDIR="$TMPDIR" PATH="$runtimePath" \
                                        REPROBUILD_STORE_ROOT="$TMPDIR/direct-store" \
                                        REPROBUILD_ACTION_CACHE_ROOT="$TMPDIR/direct-action-cache" \
                                        ${reprobuild}/bin/repro build . \
                                          --daemon=off --no-runquota \
                                          --tool-provisioning=path --progress=none --log=actions
                                    ) > "$TMPDIR/direct-build.log" 2>&1
                                    assertColdActionLog "$TMPDIR/direct-build.log"
                                    test "$(cat "$TMPDIR/direct/project/build/hello-output.txt")" = \
                                      "reprobuild packaged runtime: hello"
                                    if grep -Fq HOSTILE_SIBLING_ADAPTER_WAS_USED "$TMPDIR/direct-build.log"; then
                                      echo "packaged build selected the hostile sibling adapter" >&2
                                      exit 1
                                    fi

                                    # CodeTracer-style positive override: a writable source copy
                                    # with spaces and shell metacharacters, while every external
                                    # source/prefix remains the installed wrapper default. Start a
                                    # real isolated daemon first so --daemon=require cannot fall
                                    # back to direct execution.
                                    sourceOverride="$TMPDIR/CodeTracer source [override] #1;copy"
                                    daemonProject="$TMPDIR/daemon project [override] #1"
                                    mkdir -p "$sourceOverride" "$daemonProject"
                                    cp -R ${reprobuildSource}/. "$sourceOverride/"
                                    cp -R ${./tests/fixtures/packaged-runtime-compile}/. "$daemonProject/"
                                    chmod -R u+w "$sourceOverride" "$daemonProject"
                                    runDaemonControl start > "$TMPDIR/daemon-start.log" 2>&1
                                    runDaemonControl status > "$TMPDIR/daemon-status.log" 2>&1
                                    grep -Fq 'repro daemon: running' "$TMPDIR/daemon-status.log"
                                    (
                                      cd "$daemonProject"
                                      ${pkgs.coreutils}/bin/env -i \
                                        HOME="$HOME" TMPDIR="$TMPDIR" PATH="$runtimePath" \
                                        REPRO_DAEMON_ENDPOINT="$daemonEndpoint" \
                                        REPRO_DAEMON_STATE_DIR="$daemonState" \
                                        REPRO_DAEMON_RUNTIME_DIR="$daemonRuntime" \
                                        REPROBUILD_SOURCE_ROOT="$sourceOverride" \
                                        REPROBUILD_STORE_ROOT="$TMPDIR/daemon-store" \
                                        REPROBUILD_ACTION_CACHE_ROOT="$TMPDIR/daemon-action-cache" \
                                        ${reprobuild}/bin/repro build . \
                                          --daemon=require --no-runquota \
                                          --tool-provisioning=path --progress=none --log=actions
                                    ) > "$TMPDIR/daemon-build.log" 2>&1
                                    assertColdActionLog "$TMPDIR/daemon-build.log"
                                    test "$(cat "$daemonProject/build/hello-output.txt")" = \
                                      "reprobuild packaged runtime: hello"
                                    runDaemonControl status > "$TMPDIR/daemon-status.log" 2>&1
                                    grep -Fq 'active-sessions: 0' "$TMPDIR/daemon-status.log"
                                    runDaemonControl stop > "$TMPDIR/daemon-stop.log" 2>&1
                                    runDaemonControl status > "$TMPDIR/daemon-after-stop.log" 2>&1
                                    grep -Fq 'repro daemon: not-running' "$TMPDIR/daemon-after-stop.log"
                                    test ! -e "$daemonEndpoint"

                                    # makeWrapper defaults must preserve explicit overrides. A
                                    # deliberately broken adapter must be selected, not masked.
                                    mkdir -p "$TMPDIR/explicit-adapter/src/repro_test_adapters" \
                                      "$TMPDIR/override-project"
                                    cp -R ${./tests/fixtures/packaged-runtime-compile}/. \
                                      "$TMPDIR/override-project/"
                                    chmod -R u+w "$TMPDIR/override-project"
                                    printf '%s\n' '{.error: "EXPLICIT_ADAPTER_OVERRIDE_WAS_USED".}' \
                                      > "$TMPDIR/explicit-adapter/src/repro_test_adapters/test_runner.nim"
                                    if (
                                      cd "$TMPDIR/override-project"
                                      ${pkgs.coreutils}/bin/env -i \
                                        HOME="$HOME" TMPDIR="$TMPDIR" PATH="$runtimePath" \
                                        REPRO_TEST_ADAPTERS_SRC="$TMPDIR/explicit-adapter/src" \
                                        REPROBUILD_STORE_ROOT="$TMPDIR/override-store" \
                                        REPROBUILD_ACTION_CACHE_ROOT="$TMPDIR/override-action-cache" \
                                        ${reprobuild}/bin/repro build . \
                                          --daemon=off --no-runquota \
                                          --tool-provisioning=path --progress=none --log=actions
                                    ) > "$TMPDIR/explicit-override.log" 2>&1; then
                                      echo "packaged wrapper masked an explicit adapter override" >&2
                                      exit 1
                                    fi
                                    grep -Fq EXPLICIT_ADAPTER_OVERRIDE_WAS_USED \
                                      "$TMPDIR/explicit-override.log"

                                    # Every source/prefix used as an installed-runtime default must be
                                    # a real member of the package closure, not an ambient store path.
                                    cp ${reprobuildClosure}/store-paths "$TMPDIR/package-closure"
                                    for required in \
                                      ${reprobuildSource} \
                                      ${nimcrypto-src} \
                                      ${bearssl-src} \
                                      ${nim-stackable-hooks-src} \
                                      ${ctTraceFormatSrc} \
                                      ${io-mon-src} \
                                      ${nim-shm-gset-src} \
                                      ${nim-cli-spec-src} \
                                      ${nim-entrypoints-src} \
                                      ${nim-exec-protocols-src} \
                                      ${nim-confutils-src} \
                                      ${codetracerSrc} \
                                      ${reprobuild-ct-test-runner-src} \
                                      ${reprobuild-test-adapters-src} \
                                      ${test-certificates-tools-src} \
                                      ${runquota-src} \
                                      ${blake3Prefix} \
                                      ${pkgs.sqlite.out} \
                                      ${pkgs.xxHash} \
                                      ${pkgs.openssl.out} \
                                      ${pkgs.zstd.out} \
                                      ${pkgs.clingo}; do
                                      if ! grep -Fxq "$required" "$TMPDIR/package-closure"; then
                                        echo "missing packaged runtime closure path: $required" >&2
                                        exit 1
                                      fi
                                    done

                                    mkdir -p "$out"
                                    cp "$TMPDIR/direct-build.log" "$out/"
                                    cp "$TMPDIR/daemon-build.log" "$out/"
                                    cp "$TMPDIR/package-closure" "$out/"
              '';
          reproApp = {
            type = "app";
            program = "${reprobuild}/bin/repro";
          };
          # Windows-Runner-Binary-Cache-Deploy M1 — expose the binary-cache
          # HTTP daemon as its own package so the nixos-modules
          # `services.mcl-repro-binary-cache` systemd unit has a runnable
          # artifact to reference. It is the same `just build` closure as
          # `reprobuild` (which installs every build/bin/* entrypoint,
          # including the newly-added build/bin/repro-binary-cache); we only
          # retarget `meta.mainProgram` so `lib.getExe` resolves the daemon.
          reproBinaryCache = reprobuild.overrideAttrs (old: {
            pname = "repro-binary-cache";
            meta = (old.meta or { }) // {
              description = "Reprobuild binary-cache HTTP server daemon";
              mainProgram = "repro-binary-cache";
            };
          });
          reproBinaryCacheApp = {
            type = "app";
            program = "${reproBinaryCache}/bin/repro-binary-cache";
          };
          # Binary-Caches.md §"Client CLI Surface (`repro cache`)" — the
          # standalone `repro-binary-cache-client` package/app was RETIRED. Its
          # toolset (publish/substitute/lookup/derive-key/gen-key) was folded
          # into the `repro cache <subcommand>` dispatch shipped by the main
          # `reprobuild` package (`bin/repro`). Callers that used
          # `packages.repro-binary-cache-client` now use `packages.reprobuild`
          # and invoke `repro cache …`.
          # Portable/self-contained `repro`: package the ENTIRE `reprobuild`
          # store closure into one self-extracting, relocatable executable so
          # the CLI runs on a plain host (e.g. an im2-debian-cloud GitHub
          # Actions runner image, or a developer workstation) that has NO
          # /nix/store present.
          #
          # Why a bundle and NOT a static (musl/`--passL:-static`) build:
          #  * The single `repro` CLI links OpenSSL (`--define:ssl`) and, at
          #    MODULE-INIT time (Nim `{.dynlib.}`
          #    `DatInit`, before `main`), dlopens `libclingo.so` by the
          #    absolute path the Nim compiler baked into `.rodata`
          #    (libs/repro_solver/.../clingo_bindings.nim documents this eager
          #    load). A dlopen-by-baked-abs-path solver cannot be statically
          #    linked, and clingo/openssl/blake3/sqlite would all have to be
          #    static too. So a true static binary is infeasible here.
          #  * The bundle embeds the whole closure and, at run time, uses
          #    `nix-user-chroot` to expose the extracted store at the real
          #    `/nix/store` inside a user namespace. That makes every baked
          #    `/nix/store/...` rpath, PT_INTERP, and the clingo dlopen path
          #    resolve WITHOUT a real `/nix/store` on the host. It requires
          #    unprivileged user namespaces (default on the target Debian
          #    image).
          #
          # This is the machinery behind `nix bundle --bundler
          # github:NixOS/bundlers#toArx .#reprobuild`, but NOT the stock
          # bundler: that one's nix-user-chroot hid /bin (so every `/bin/sh`
          # spawn failed), started repro in `/` instead of the caller's
          # directory, and emptied PATH. nix/repro-portable/package.nix
          # assembles the same arx + nix-user-chroot pieces with those fixed;
          # `checks.repro-portable-host-root` proves it against a host root
          # without /nix, and proves that it refuses a host that has one (its
          # sandbox's /nix is its own store, which would hide the host's
          # Nix). It ADDS to — and does not disturb —
          # `packages.default`/`packages.reprobuild` or `just build`.
          reproPortable = pkgs.callPackage ./nix/repro-portable/package.nix {
            inherit reprobuild;
            nix-bundle-src = bundlers.inputs.nix-bundle;
          };

          # The language toolchains the Mode 2/3 convention tests drive --
          # `libs/repro_standard_provider/tests/test_<lang>_*_convention` and
          # the `mixed/*` cross-language cases -- for `devShells.default`.
          # Each case probes PATH and SKIPS without its toolchain; before
          # these were in the dev shell, every one of those cases skipped on
          # Linux, so the conventions were never exercised on the platform
          # the suite runs on.
          #
          # They are part of the DEFAULT shell, not a separate test shell: the
          # dev shell a project declares is the one its tests run in. The cost
          # is closure size -- they add 12.4 GiB to the shell's 4.9 GiB
          # (x86_64-linux, measured 2026-09-27) -- a one-time store cost per
          # pin, not a per-entry one.
          #
          # Pins mirror `repro.nim`'s Windows fixture constants where nixpkgs
          # carries the pinned line: the .NET 8.0 SDK band, JDK 21, Gradle 8,
          # FPC 3.2.2 and Swift 5.10.1 (the nixpkgs defaults happen to be
          # those exact versions). Go is the exception: nixpkgs has removed
          # the end-of-life 1.23 line, so it is nixpkgs' current Go. Zig is
          # the other: 0.14, where the Windows fixtures pin 0.13. This zig is
          # also the one `repro.nim` declares (`zig >=0.14 <0.15`) and links
          # the monitor shim with under a zig target, and zig 0.13 binds the
          # pthread symbols the shim calls to `libpthread.so.0`, so a shim it
          # links needs that library (`repro.nim`'s zig entry says why that
          # matters).
          #
          # ONE bin directory, and a curated one, rather than the packages
          # themselves. GNAT and gfortran are cc-wrappers whose `bin/` also
          # carries `gcc`, `g++`, `cc`, `ld`, `as`, ...; putting them in
          # `packages` would put GCC 13 (GNAT's) ahead of the shell's own
          # compiler for every `nim c`. Only names the C toolchain does not
          # own are linked. gnatmake does not need the shadowed names: its
          # wrapper passes `-B<its own bin>` to the compiler driver (verified:
          # builds and runs an Ada hello with GCC 15 first on PATH).
          # Packages unavailable on the current platform are dropped rather
          # than failing the shell, so a missing one is a SKIP there too.
          #
          # `repro.nim`'s `devEnv:` names the same set for the repro-native
          # (non-flake) activation; keep the two lists in step.
          conventionTestToolchains =
            let
              # `availableOn` checks meta.platforms only; a package nixpkgs
              # marks broken on this platform (fpc on x86_64-darwin) is just as
              # unusable, and evaluating it refuses the whole dev shell.
              available = pkgs.lib.filter (
                p: pkgs.lib.meta.availableOn pkgs.stdenv.hostPlatform p && !(p.meta.broken or false)
              );
              toolchains = available (
                [
                  pkgs.go
                  pkgs.rustc
                  pkgs.cargo
                  # The test runner the sized-nextest case drives.
                  pkgs.cargo-nextest
                  # The test runner the sized-Playwright case drives
                  # (`playwright test`; browserless specs, no browser is
                  # launched).
                  pkgs.playwright-test
                  pkgs.gfortran
                  pkgs.fpc
                  pkgs.ldc
                  pkgs.zig_0_14
                  pkgs.meson
                  pkgs.crystal
                  pkgs.shards
                  pkgs.dotnet-sdk_8
                  pkgs.elixir
                  pkgs.erlang
                  pkgs.rebar3
                  pkgs.jdk21
                  pkgs.maven
                  pkgs.gradle_8
                  pkgs.ghc
                  pkgs.cabal-install
                  pkgs.ocaml
                  pkgs.dune_3
                  pkgs.php
                  pkgs.php.packages.composer
                  pkgs.ruby
                  pkgs.bundler
                  pkgs.swift
                  pkgs.swiftpm
                  # tests/unit/t_uv_locked_group_env.nim locks and installs a real backend with it.
                  pkgs.uv
                ]
                # GNAT's bootstrap binary exists only for x86_64 Linux at
                # this pin. Its broad meta.platforms passes availableOn, but
                # forcing the dependency on ARM64 throws during evaluation.
                ++ pkgs.lib.optionals (pkgs.stdenv.isLinux && pkgs.stdenv.hostPlatform.isx86_64) [
                  pkgs.gnat
                ]
              );
              # Names the dev shell's C toolchain owns. A link under one of
              # these would shadow it (see above).
              shadowed = [
                "addr2line"
                "ar"
                "as"
                "c++"
                "c++filt"
                "cc"
                "cpp"
                "dwp"
                "elfedit"
                "g++"
                "gcc"
                "gprof"
                "ld"
                "ld.bfd"
                "ld.gold"
                "ld.lld"
                "lld"
                "nm"
                "objcopy"
                "objdump"
                "ranlib"
                "readelf"
                "size"
                "strings"
                "strip"
                "clang"
                "clang++"
                "clang-cpp"
              ];
            in
            pkgs.runCommand "reprobuild-convention-test-toolchains" { } ''
              mkdir -p $out/bin
              for pkg in ${pkgs.lib.escapeShellArgs toolchains}; do
                [ -d "$pkg/bin" ] || continue
                for exe in "$pkg"/bin/*; do
                  name=$(basename "$exe")
                  case " ${toString shadowed} " in *" $name "*) continue ;; esac
                  # First package wins, so the list order above is priority.
                  [ -e "$out/bin/$name" ] || ln -s "$exe" "$out/bin/$name"
                done
              done
            '';
        in
        {
          apps.default = reproApp;
          apps.repro = reproApp;
          apps.repro-binary-cache = reproBinaryCacheApp;

          packages.default = reprobuild;
          packages.reprobuild = reprobuild;
          # The name the Nix helper library and its consumers use
          # (`reprobuild.packages.<system>.repro`, spec §The Nix helper
          # library): the same package, whose wrapper already makes the
          # installed `repro` compile profiles with no checkout and no
          # consumer-side environment (GM1/GM1l). `readIntent`'s IFD derivation
          # runs it in the build sandbox as is; `checks.lib-intent-ifd` is
          # the proof.
          packages.repro = reprobuild;
          # The Nim fork toolchain, exposed for standalone build/verification.
          packages.nim-fork = nimFork;
          packages.repro-binary-cache = reproBinaryCache;
          # The optional exact solvers of the layout search (OR-Tools CP-SAT),
          # a separate executable the engine never links
          # (Build-Layout-Analysis-And-Search D3).
          packages.reprobuild-optimizer =
            pkgs.callPackage ./tools/reprobuild-optimizer/package.nix { };
          # Self-contained, /nix/store-free `repro` (see `reproPortable`).
          # Linux only: the bundle runs the closure in a user-namespace chroot
          # (`nix-user-chroot`, whose meta.platforms is Linux), so on darwin
          # the output could not even be evaluated, and `nix flake check
          # --all-systems` stopped there. A dynamic attribute whose name is
          # `null` is omitted, which keeps the output out of the darwin
          # package sets instead of declaring one that throws.
          packages.${if pkgs.stdenv.hostPlatform.isLinux then "repro-portable" else null} = reproPortable;

          checks = {
            inherit pre-commit-check;
            package-build = reprobuild;
            # The package carries repro's shell completion where Nix-managed
            # shells read a profile's completions: bash-completion and fish
            # through XDG_DATA_DIRS, zsh through its fpath. Each script must
            # be there, must call `repro __complete` (a script that does not
            # completes nothing), and zsh's must start with the `#compdef`
            # tag compinit registers it by. package.nix generates them in
            # postInstall; a build that dropped one of its
            # installShellCompletion arguments fails here.
            reprobuild-completion-files =
              pkgs.runCommand "reprobuild-completion-files" { } ''
                set -eu
                for f in \
                  share/bash-completion/completions/repro \
                  share/zsh/site-functions/_repro \
                  share/fish/vendor_completions.d/repro.fish; do
                  test -s "${reprobuild}/$f" || {
                    echo "reprobuild-completion-files: ${reprobuild}/$f is missing or empty" >&2
                    exit 1
                  }
                  grep -q __complete "${reprobuild}/$f" || {
                    echo "reprobuild-completion-files: ${reprobuild}/$f does not call repro __complete" >&2
                    exit 1
                  }
                done
                first="$(head -n 1 "${reprobuild}/share/zsh/site-functions/_repro")"
                test "$first" = '#compdef repro' || {
                  echo "reprobuild-completion-files: _repro starts with '$first', not '#compdef repro'" >&2
                  exit 1
                }
                mkdir -p "$out"
              '';
            # The nixpkgs-format package cannot parse reprobuild.nimble for its
            # own version -- reading `${src}/reprobuild.nimble` at eval time is
            # import-from-derivation, which nixpkgs forbids -- so it carries a
            # literal default and this check is what keeps the literal honest.
            # Without it the fork would happily ship a `reprobuild-0.1.0`
            # derivation built from 0.1.3 sources.
            #
            # The comparison is scripts/check_package_nix_version.sh, the same
            # script `just lint` runs on the tree -- one implementation, so the
            # local gate (the only one the CI-less `agents` branch has) and
            # this check cannot disagree. Here it is given the version this
            # flake parsed and builds with. The script COUNTS its matches: a
            # literal line that stops matching (renamed argument, reformatted
            # file) fails rather than passing vacuously on an empty match.
            nixpkgs-package-version-sync =
              pkgs.runCommand "reprobuild-nixpkgs-package-version-sync"
                {
                  packageNix = ./nix/pkgs/by-name/re/reprobuild/package.nix;
                  checkScript = ./scripts/check_package_nix_version.sh;
                  nimbleVersion = version;
                }
                ''
                  set -eu
                  bash "$checkScript" --package-nix "$packageNix" \
                    --nimble-version "$nimbleVersion"
                  mkdir -p "$out"
                '';
            # The sibling of the version check for the source arguments.
            # package.nix's defaults are one coherent snapshot of a PUBLISHED
            # reprobuild commit: `src` names it, its `reprobuild.nimble`
            # carries the `version` literal, and its `flake.lock` pins every
            # `*Src` default of package.nix and nim-fork.nix. That snapshot is
            # what a nixpkgs consumer builds with -- it has no flake plumbing
            # to override them -- and before this check six defaults had
            # drifted from any lock, one of them (io-mon) by 46 commits.
            #
            # It compares against the lock OF THE `src` COMMIT, not this
            # tree's: this tree's lock moves with every sibling pin refresh
            # (dozens a month), and a default cannot name the commit that
            # contains it, so "mirror this tree's lock" could only be kept
            # green by editing package.nix on every refresh. The snapshot
            # moves only when someone moves `src` (with `version` and the
            # defaults, together). The `src` tree is fetched at evaluation
            # time by its rev and its own hash (a locked, pure fetch), so a
            # wrong `src` hash fails here too. Each default's rev must equal
            # the lock node's, and its hash the node's `narHash` where the
            # lock records one. A source input this tree gained after
            # the `src` commit is held to THIS tree's lock instead, until the
            # next release snapshot moves `src` past it (`pending` in the
            # result names those). Decided at evaluation time, like `lib-tests`,
            # so it builds nothing.
            nixpkgs-package-src-sync =
              let
                defaultSrc = defaultPackage.src;
                srcTree = builtins.fetchTree {
                  type = "github";
                  owner = "metacraft-labs";
                  repo = "reprobuild";
                  inherit (defaultSrc) rev;
                  narHash = defaultSrc.outputHash;
                };
                lock = builtins.fromJSON (builtins.readFile "${srcTree}/flake.lock");
                rootInputs = lock.nodes.${lock.root}.inputs;
                srcNimbleVersion = nimbleVersionOf "${srcTree}/reprobuild.nimble";
                lockedOf = input: lock.nodes.${rootInputs.${input}}.locked;
                # A source input this tree gained AFTER the `src` commit has
                # no node in that commit's lock, and cannot have one until the
                # next release moves `src`. Until then its default mirrors
                # THIS tree's flake.lock, the only lock that pins it; the
                # release snapshot then holds it to the `src` lock like every
                # other entry. An input in neither lock is still an error.
                treeLock = builtins.fromJSON (builtins.readFile ./flake.lock);
                treeRootInputs = treeLock.nodes.${treeLock.root}.inputs;
                # CodeTracer and its trace-format source are read from the pin
                # set (nix/codetracer-pin.nix), not locked by name. A `src`
                # commit whose lock still has `codetracer-src` /
                # `ct-trace-format-src` NODES is held to them as before; a
                # later one, to the pin set ITS lock names: CodeTracer at that
                # pin's rev and narHash, the trace-format source at the
                # revision that CodeTracer's repro.lock names (rev only:
                # repro.lock records no NAR hash).
                derivedInputs = sourceInputs."pin-derived";
                hasSrcNode = input: builtins.isString (rootInputs.${input} or null);
                isDerived = input: builtins.elem input derivedInputs && !(hasSrcNode input);
                srcCodetracerPin =
                  let
                    pinSet =
                      if hasSrcNode "metacraft-github-actions" then
                        lockedOf "metacraft-github-actions"
                      else
                        throw "reprobuild nixpkgs-package-src-sync: the `src` commit ${defaultSrc.rev}'s flake.lock locks neither `codetracer-src` nor `metacraft-github-actions`, so nothing says which CodeTracer its package.nix defaults snapshot";
                    pinTree = builtins.fetchTree {
                      inherit (pinSet)
                        type
                        owner
                        repo
                        rev
                        narHash
                        ;
                    };
                  in
                  import ./nix/codetracer-pin.nix {
                    codetracer = builtins.fromJSON (builtins.readFile "${pinTree}/pins/codetracer.json");
                  };
                derivedLocked =
                  input:
                  if input == "codetracer-src" then
                    { inherit (srcCodetracerPin.pin) rev narHash; }
                  else
                    { inherit (srcCodetracerPin.traceFormatEntryOf srcCodetracerPin.codetracer) rev; };
                pendingInputs = args:
                  builtins.filter (input: !(rootInputs ? ${input}) && treeRootInputs ? ${input}) (
                    builtins.attrValues args
                  );
                defaultNimFork = pkgs.callPackage ./nix/pkgs/by-name/re/reprobuild/nim-fork.nix { };
                defaultPackage = pkgs.callPackage ./nix/pkgs/by-name/re/reprobuild/package.nix {
                  # Same as the flake's own call: the pinned nixpkgs spells it
                  # `xxHash`. Not a source argument.
                  xxhash = pkgs.xxHash;
                  # Construct the snapshot with its own published runtime. The
                  # main package above uses this tree's newer RunQuota input.
                  runquotaTools = snapshotRunquotaTools;
                };
                snapshotRunquotaTools =
                  (builtins.getFlake "github:metacraft-labs/runquota/${(lockedOf "runquota-src").rev}")
                  .packages.${system}.default;
                # argument -> the flake input passed for it (see the
                # `callPackage` calls of package.nix and nim-fork.nix above).
                # One table, read here and by scripts/check_package_nix_pending_sources.py.
                sourceInputs = builtins.fromJSON (builtins.readFile ./nix/package-source-inputs.json);
                packageArgs = sourceInputs."package.nix";
                nimForkArgs = sourceInputs."nim-fork.nix";
                problems =
                  file: sources: args:
                  pkgs.lib.concatLists (
                    pkgs.lib.mapAttrsToList (
                      arg: input:
                      let
                        src = sources.${arg};
                        inSrcLock = rootInputs ? ${input};
                        derived = isDerived input;
                        lockName =
                          if derived then
                            "the CodeTracer pin the `src` commit's flake.lock locks"
                          else if inSrcLock then
                            "the `src` commit's flake.lock"
                          else
                            "this tree's flake.lock (`${input}` postdates the `src` commit)";
                        locked =
                          if derived then
                            derivedLocked input
                          else if inSrcLock then
                            lockedOf input
                          else
                            treeLock.nodes.${treeRootInputs.${input}}.locked;
                      in
                      if !(sources ? ${arg}) then
                        [ "${file}: `${arg}` is not in passthru.sources" ]
                      else if !derived && !inSrcLock && !(treeRootInputs ? ${input}) then
                        [
                          "${file}: `${arg}`: neither the `src` commit's flake.lock nor this tree's has an input `${input}`"
                        ]
                      else if (src.rev or null) != locked.rev then
                        [
                          "${file}: `${arg}` defaults to rev ${toString (src.rev or null)}, ${lockName} pins `${input}` at ${locked.rev}"
                        ]
                      else if locked ? narHash && (src.outputHash or null) != locked.narHash then
                        [
                          "${file}: `${arg}` hash ${toString (src.outputHash or null)} != ${lockName} `${input}` narHash ${locked.narHash}"
                        ]
                      else
                        [ ]
                    ) args
                  );
                # Vacuity guard: the two tables cover every source argument
                # each file exposes, so a new `*Src` argument cannot escape.
                coverage =
                  file: sources: args:
                  pkgs.lib.optional (builtins.attrNames sources != builtins.attrNames args)
                    "${file}: passthru.sources (${toString (builtins.attrNames sources)}) and this check's table (${toString (builtins.attrNames args)}) name different arguments";
                versionProblem = pkgs.lib.optional (srcNimbleVersion != defaultPackage.version) "package.nix: `version` is ${defaultPackage.version}, but the `src` commit (${defaultSrc.rev}) has reprobuild.nimble version ${srcNimbleVersion}";
                found =
                  versionProblem
                  ++ coverage "package.nix" defaultPackage.sources packageArgs
                  ++ coverage "nim-fork.nix" defaultNimFork.sources nimForkArgs
                  ++ problems "package.nix" defaultPackage.sources packageArgs
                  ++ problems "nim-fork.nix" defaultNimFork.sources nimForkArgs;
              in
              if found == [ ] then
                pkgs.writeText "reprobuild-nixpkgs-package-src-sync" (
                  builtins.toJSON {
                    checked =
                      builtins.length (builtins.attrNames packageArgs)
                      + builtins.length (builtins.attrNames nimForkArgs);
                    # Checked against this tree's lock until `src` moves.
                    pending = pendingInputs packageArgs ++ pendingInputs nimForkArgs;
                  }
                )
              else
                throw "reprobuild nixpkgs-package-src-sync: package.nix defaults are not the snapshot of their `src` commit ${defaultSrc.rev}:\n${builtins.concatStringsSep "\n" found}";
            # CodeTracer and the codetracer-trace-format-nim source it compiles
            # with are one dependency. The CodeTracer revision comes from the
            # organisation's pin (pins/codetracer.json in
            # metacraft-github-actions); the trace-format revision is the one
            # that CodeTracer revision's own `repro.lock` names, because the
            # executable's solve governs its transitive pinned solution
            # (reprobuild-pm `spec/Cross-Repo-Source-Consumption.md` §6). It
            # used to be a second, hand-moved flake input, and drifted
            # (reprobuild-pm issue 2026-10-04 "reprobuild pins a trace-format
            # older than its own CodeTracer pin calls"); it is now derived in
            # nix/codetracer-pin.nix, so within this flake the pair cannot
            # disagree. This check asserts that construction (a CodeTracer
            # tree with no `repro.lock`, or not exactly one trace-format entry,
            # fails evaluation rather than falling back to anything), and
            # holds the one remaining hand-written copy of the pair to it:
            # `.github/sibling-repos`, which clones `../codetracer` and
            # `../codetracer-trace-format-nim` for CI. The clone action has no
            # way to read the pin, so those two entries name the revisions
            # explicitly and this check fails when either differs from the pin.
            #
            # They are compared with the PIN, not with an override of
            # `codetracer-src`: CI never overrides. Decided at evaluation time,
            # like `nixpkgs-package-src-sync`, so it builds nothing and runs for
            # every system; `nix flake check` or
            # `nix build .#checks.<system>.ct-trace-format-pin-coherence`.
            ct-trace-format-pin-coherence =
              let
                fail = msg: throw "reprobuild ct-trace-format-pin-coherence: ${msg}";
                pin = codetracerPin.pin;
                pinnedTraceFormat = codetracerPin.traceFormatEntryOf codetracerPin.codetracer;
                usedTraceFormat = codetracerPin.traceFormatEntryOf codetracerSrc;
                # `.github/sibling-repos` entries, comments and blanks dropped.
                siblingEntries = builtins.filter (entry: entry != "") (
                  map (
                    line:
                    let
                      m = builtins.match "[[:space:]]*([^#[:space:]]*).*" line;
                    in
                    if m == null then "" else builtins.head m
                  ) (pkgs.lib.splitString "\n" (builtins.readFile ./.github/sibling-repos))
                );
                siblingRef =
                  name:
                  let
                    hits = builtins.filter (pkgs.lib.hasPrefix "${name}=") siblingEntries;
                  in
                  if builtins.length hits != 1 then
                    fail ".github/sibling-repos has ${toString (builtins.length hits)} `${name}=<revision>` entries, expected exactly 1"
                  else
                    pkgs.lib.removePrefix "${name}=" (builtins.head hits);
                ciCodetracer = siblingRef "codetracer";
                ciTraceFormat = siblingRef "codetracer-trace-format-nim";
              in
              if (ctTraceFormatSrc.rev or null) != usedTraceFormat.rev then
                fail "the trace-format source is ${toString (ctTraceFormatSrc.rev or "<no rev>")}, but the CodeTracer source's repro.lock names ${usedTraceFormat.rev}"
              else if !codetracerOverridden && (codetracerSrc.rev or null) != pin.rev then
                fail "the CodeTracer source is ${toString (codetracerSrc.rev or "<no rev>")}, but pins/codetracer.json names ${pin.rev}"
              else if ciCodetracer != pin.rev then
                fail ".github/sibling-repos clones CodeTracer at `${ciCodetracer}`, but pins/codetracer.json names ${pin.rev}. Set `codetracer=${pin.rev}` there (and `codetracer-trace-format-nim=${pinnedTraceFormat.rev}`, the revision that CodeTracer revision's repro.lock names)."
              else if ciTraceFormat != pinnedTraceFormat.rev then
                fail ".github/sibling-repos clones codetracer-trace-format-nim at `${ciTraceFormat}`, but CodeTracer ${pin.rev} (pins/codetracer.json) was built against ${pinnedTraceFormat.rev} (its repro.lock). Set `codetracer-trace-format-nim=${pinnedTraceFormat.rev}` there."
              else
                pkgs.writeText "reprobuild-ct-trace-format-pin-coherence" (
                  builtins.toJSON {
                    codetracer = pin.rev;
                    trace-format = pinnedTraceFormat.rev;
                    codetracer-overridden = codetracerOverridden;
                  }
                );
            packaged-runtime-compile = packagedRuntimeCompileCheck;

            # ── The Nix helper library (GM5) ──────────────────────────────
            # `lib-tests` and `lib-home-manager` are decided at EVALUATION
            # time (the derivation exists only when every case passes), so
            # `nix flake check --all-systems` checks them for every system,
            # darwin included, from a Linux evaluator and vice versa.
            lib-tests =
              let
                result = import ./nix/tests/lib.nix {
                  inherit (pkgs) lib;
                  inherit reprobuildLib;
                  libFor = reprobuildLibFor;
                  root = ./.;
                };
              in
              if result.failures == [ ] then
                pkgs.writeText "reprobuild-lib-tests" (builtins.toJSON result.counts)
              else
                throw "reprobuild lib-tests: ${toString (builtins.length result.failures)} failure(s):\n${builtins.toJSON result.failures}";
            lib-home-manager = import ./nix/tests/home-manager.nix {
              inherit pkgs system;
              inherit (pkgs) lib;
              homeManager = inputs.nixos-modules.inputs.home-manager-unstable;
              intentModule = intentHomeManagerModule;
              brewIntentModule = brewFixtureHomeManagerModule;
              root = ./.;
            };
            # The user reference page of the library and the module
            # (docs/users/content/reference/nix-library.md) names every
            # public function of the library with its arguments, and its
            # options region is what the module declares
            # (nix/tests/lib-reference.nix). The build fails listing each
            # difference; `nix eval --raw .#checks.<system>.lib-reference.render`
            # prints the options region to paste. A control run against the
            # page with one option deleted must fail too. Each option's
            # description must also meet the user-page style rules a pattern
            # can decide (no `--` or `->` in prose, no "Reprobuild"
            # mid-sentence, no undefined "IFD", identifiers in code spans,
            # sentences of at most 30 words); a probe per rule must be
            # rejected and a set of acceptable sentences accepted.
            lib-reference =
              let
                result = import ./nix/tests/lib-reference.nix {
                  inherit (pkgs) lib;
                  inherit reprobuildLib;
                  intentOptions =
                    (inputs.nixos-modules.inputs.home-manager-unstable.lib.homeManagerConfiguration {
                      inherit pkgs;
                      modules = [
                        intentHomeManagerModule
                        {
                          home = {
                            username = "reference";
                            homeDirectory = if pkgs.stdenv.isDarwin then "/Users/reference" else "/home/reference";
                            stateVersion = "25.05";
                          };
                        }
                      ];
                    }).options.reprobuild.intent;
                  pageText = builtins.readFile ./docs/users/content/reference/nix-library.md;
                };
                problems =
                  result.failures
                  ++ pkgs.lib.optional (result.controlFailures == [ ])
                    "the control (the page without option ${result.controlOption}) passed, so the check proves nothing"
                  ++ pkgs.lib.optional (reprobuildLib ? resolveRealizationSource && result.sourceControlFailures == [ ])
                    "the realization-source control (the packages bullet without attribute) passed, so that comparison proves nothing"
                  ++ map (p: "the description style check got its probe wrong: ${p}") result.styleControlPasses;
              in
              pkgs.runCommand "reprobuild-lib-reference"
                {
                  problems = builtins.concatStringsSep "\n" problems;
                  passthru = { inherit (result) render; };
                }
                ''
                  if [ -n "$problems" ]; then
                    echo "reprobuild lib-reference: docs/users/content/reference/nix-library.md does not match the library, or an option description breaks the user-page style:" >&2
                    printf '%s\n' "$problems" | sed 's/^/  - /' >&2
                    exit 1
                  fi
                  echo ok > $out
                '';
            # readIntent's IFD mode: the packaged `repro` exports the fixture
            # profiles inside the build sandbox, on the EVALUATOR's system
            # (`builtins.currentSystem` under `--impure`, else this check's
            # own system), and the result must say what the committed
            # snapshots say, evaluated for this check's target system. Under
            # `nix flake check --impure --all-systems` on Linux the darwin
            # checks therefore evaluate an export Linux produced -- the
            # non-native evaluator case.
            lib-intent-ifd = import ./nix/tests/intent-ifd.nix {
              inherit pkgs system reprobuildLib;
              buildSystem = builtins.currentSystem or system;
              root = ./.;
            };
            # ── Host facts (GM6) ──────────────────────────────────────────
            # `homeManagerFacts` over a real Home Manager configuration:
            # its evaluated half is decided at evaluation time, its
            # digests when built on this check's system.
            lib-host-facts = import ./nix/tests/host-facts.nix {
              inherit pkgs system reprobuildLib;
              inherit (pkgs) lib;
              homeManager = inputs.nixos-modules.inputs.home-manager-unstable;
              root = ./.;
            };
            # `homeEquivalenceCheck` end to end: the packaged `repro home
            # facts` / `repro home compare` against `homeManagerFacts`, an
            # equivalent pair that must pass and a diverged one that must
            # fail.
            lib-home-equivalence = import ./nix/tests/home-equivalence.nix {
              inherit pkgs system reprobuildLib;
              inherit (pkgs) lib;
              homeManager = inputs.nixos-modules.inputs.home-manager-unstable;
              root = ./.;
            };
            packaged-runquota-runtime-wrapper = pkgs.callPackage ./nix/tests-runquota-runtime-wrapper.nix {
              inherit reprobuild runquotaTools;
            };
            # The portable bundle, run on a host-shaped root with NO /nix
            # (merged-/usr, busybox + static git, as on a Debian runner image):
            # repro must spawn `/bin/sh`, start in the caller's directory, and
            # carry a real `hooks ensure` + `git checkout` round trip. The
            # stock nix-user-chroot is the negative control and must fail all
            # four. Then the same root with a host /nix bound in: the bundle
            # must refuse to start, before extracting anything, naming what
            # to install instead; the bundle minus that guard is the negative
            # control and must fail all four. Linux only, like the bundle. It
            # builds the full ~800 MB archive; run it alone with
            # `nix build .#checks.x86_64-linux.repro-portable-host-root`.
            ${if pkgs.stdenv.hostPlatform.isLinux then "repro-portable-host-root" else null} =
              pkgs.callPackage ./nix/tests/repro-portable-host-root.nix {
                inherit reproPortable;
              };
            repo-requirements =
              pkgs.runCommand "reprobuild-repo-requirements" { nativeBuildInputs = [ pkgs.just ]; }
                ''
                  cp -R ${./.} source
                  chmod -R u+w source
                  cd source
                  ${pkgs.bash}/bin/bash scripts/check_repo_requirements.sh
                  mkdir -p $out
                '';
          };

          devShells.default = pkgs.mkShell {
            STACKABLE_HOOKS_BUILT_TOOLS_DIR =
              if pkgs.stdenv.isDarwin then
                "${inputs.stackable-hooks-macos-tools.packages.${system}.default}"
              else
                "";
            # Framework regression uses a real GCC without putting its cc ahead
            # of the shell's clang. /usr/bin/gcc on Darwin is Apple clang.
            REPRO_TEST_DARWIN_GCC = if pkgs.stdenv.isDarwin
              then pkgs.lib.getExe pkgs.gcc else "";
            inputsFrom = [ pkgs.nix ];
            # repro_solver's clingo bindings dlopen libclingo.so at module init.
            # build_apps.sh clears NIX_LDFLAGS + LD_LIBRARY_PATH for every `nim c`
            # (the .rodata-bake guard) so the binaries carry a bare
            # `dlopen("libclingo.so")` with no rpath and rely on a runtime
            # LD_LIBRARY_PATH (as build_apps.sh documents). Provide it so `repro`
            # and the test binaries resolve clingo under `dev-exec`/CI `just test`.
            # zstd is the same story: the binary-cache client dlopen()s
            # libzstd.so.1 at runtime (its DT_RPATH is only patched into the Nix
            # package build's binaries, not the `just bootstrap` binaries the
            # ct build and `just test` run), so add it here too — otherwise a
            # bootstrapped `repro` aborts with "could not load: libzstd.so.1".
            # openssl is likewise dlopen'd: binaries built `--define:ssl` (e.g.
            # repro-harvest-apt's HTTPS fetch via std/net) carry a bare
            # `dlopen("libcrypto.so.3")`, so a bootstrapped `repro` aborts with
            # "could not load: libcrypto.so" in the bare dev shell without it.
            #
            # pcre is here for a DIFFERENT reason, and the distinction matters
            # for anyone tempted to "fix" it in the nim-fork derivation
            # (`nix/pkgs/by-name/re/reprobuild/nim-fork.nix`) instead. The
            # Nim toolchain IS self-contained: that derivation already lists
            # pcre in `buildInputs` and patchelfs the pcre lib dir into
            # `bin/nim`'s RUNPATH, and a bare `nim --version` loads
            # `libpcre.so.1` fine. What breaks is monitored execution. The
            # provider-compile edge runs `nim c` under automatic monitoring,
            # which LD_PRELOADs `librepro_monitor_shim.so`; the shim interposes
            # `dlopen`, so the forwarded call is issued from the shim's own DSO
            # and the monitored binary's DT_RUNPATH stops governing the lookup:
            # `LD_PRELOAD=<shim> nim --version` fails with "could not load:
            # libpcre.so(.3|.1|)" while the identical command without the shim
            # succeeds. LD_LIBRARY_PATH is process-global — consulted before
            # any DT_RUNPATH and independent of which DSO issued the call — so
            # listing pcre here restores resolution under interposition. The
            # durable fix is in io-mon's dlopen hook, which should resolve
            # against the calling binary's link map; that lives in io-mon's
            # repo, not this one. `scripts/check_toolchain_dlopen.sh` guards
            # this whole class (see `just check-toolchain-dlopen`).
            #
            # THE INVARIANT THIS VARIABLE PUTS EVERY SHELL SUBPROCESS UNDER:
            # one glibc reaches a process. `LD_LIBRARY_PATH` is process-global
            # and is consulted BEFORE any DT_RUNPATH, so every directory listed
            # here is offered to binaries this shell did not build — and the
            # glibc those libraries were built against comes with them. A
            # program on PATH that runs on a DIFFERENT glibc then has two in
            # its address space and dies before `main` if the older `libc.so.6`
            # is missing a symbol version the newer one requires. The remedy is
            # never to trim this list (see `pkgs.git` in `packages` below for
            # why that does not work): it is for the shell to PROVIDE the
            # programs it does this to, so they come from the same nixpkgs.
            # `scripts/check_dev_shell_env.sh` holds that invariant.
            #
            # ITS SCOPE IS THE PROGRAMS REPROBUILD ITSELF RUNS
            # (`DEV_SHELL_SUBPROCESS_TOOLS` in `scripts/lib/dev_shell_overrides.sh`,
            # plus `$REPRO_SYSTEMD_ANALYZE`), and for those `just lint` refuses.
            # The variable reaches every other program started here too: on a
            # host whose libc is older than this nixpkgs' glibc, a host program
            # that links one of these sonames (ssh / scp / openssl
            # via libcrypto, zstd via libzstd, systemctl via libsystemd-shared)
            # loads this shell's copy and dies before `main`. The shell cannot
            # provide every program a contributor might start, so for those
            # `just lint` WARNS instead, naming each broken program on PATH,
            # the library that breaks it and the remedy (`env -u
            # LD_LIBRARY_PATH <program>`, or provide it here if reprobuild
            # starts it).
            LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath (
              [
                pkgs.clingo
                pkgs.zstd
                pkgs.openssl
                pkgs.pcre
              ]
              # SwiftPM's generated manifest executables need libdispatch;
              # they do not inherit the SwiftPM executable's RUNPATH.
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.swift-corelibs-libdispatch ]
            );
            # The source bootstrap (`config.nims`) and the helpers Reprobuild
            # compiles for itself (`externalHashFlags`) both bake an OpenSSL
            # directory into `-L` and RPATH. Name this shell's own target
            # OpenSSL so neither falls back to a store glob, whose first match
            # on a mixed-architecture store was a 32-bit build.
            OPENSSL_LIBDIR = "${pkgs.openssl.out}/lib";
            BLAKE3_PREFIX = blake3Prefix;
            NIMCRYPTO_SRC = nimcrypto-src;
            BEARSSL_SRC = bearssl-src;
            STACKABLE_HOOKS_SRC = "${nim-stackable-hooks-src}/src";
            CODETRACER_TRACE_FORMAT_NIM_SRC = codeTracerTraceFormatNimSrc;
            IO_MON_SRC = "${io-mon-src}/src";
            SHM_GSET_SRC = "${nim-shm-gset-src}/src";
            CLI_SPEC_SRC = "${nim-cli-spec-src}/src";
            ENTRYPOINTS_SRC = "${nim-entrypoints-src}/src";
            EXEC_PROTOCOLS_SRC = "${nim-exec-protocols-src}/src";
            CONFUTILS_SRC = "${nim-confutils-src}";
            # Kernel UAPI syscall tables for the CONF-3 lease-floor derivation
            # (scripts/derive_lease_floor_syscalls.py); NixOS has no /usr/include.
            REPRO_LINUX_UAPI_INCLUDE =
              pkgs.lib.optionalString pkgs.stdenv.isLinux "${pkgs.linuxHeaders}/include";
            # The other input of that derivation, and of CONF-4's
            # `systemd-analyze security` (scripts/check_daemon_worker_unit_confinement.py):
            # both scripts run THIS binary and refuse to fall back to PATH.
            # The host's would make the lint verdict depend on the host --
            # `@system-service` expands differently per systemd revision (257
            # derived a floor three syscalls short of the committed one) -- and
            # a host binary started under LD_LIBRARY_PATH above loads a second
            # glibc and dies before `main` (reprobuild-pm issue
            # 2026-10-22-lint-confinement-check-runs-the-hosts-systemd-analyze).
            # A variable and not `packages`: on PATH, nixpkgs' systemctl & co.
            # would shadow the host's, which must match the running manager.
            REPRO_SYSTEMD_ANALYZE =
              pkgs.lib.optionalString pkgs.stdenv.isLinux "${pkgs.systemd}/bin/systemd-analyze";
            # The POSIX shell the add-on's boot-hold unit runs under on Debian
            # and Ubuntu (/bin/sh is dash there). The add-on's unit tests run
            # that unit's script under THIS binary, so a bashism in it fails
            # here instead of on a guest's boot; the ambient sh is bash on
            # NixOS and accepts what dash would not.
            REPRO_DASH = pkgs.lib.optionalString pkgs.stdenv.isLinux "${pkgs.dash}/bin/dash";
            # git 2.39.5, the CI runners' git, for the tests that must hold
            # with an older git than this shell's (the lock-pinned producer
            # checkout: tests/integration/t_lock_pinned_fetch_reads_no_lock_value_as_an_option.nim).
            # A variable and not `packages`: on PATH it would replace the
            # shell's git for everything else. Linux only: how git parses its
            # arguments does not depend on the platform, and the CI test job
            # that must run the case is Linux.
            REPRO_TEST_OLDER_GIT = pkgs.lib.optionalString pkgs.stdenv.isLinux "${
              pkgs.callPackage ./nix/pkgs/older-git-for-tests.nix { }
            }/bin/git";
            # The MinGW-w64 gcc that scripts/check_portable_engine_closure.sh
            # compiles the engine's generated Windows C with, syntax only, so a
            # binding to a function Windows lacks (POSIX `realpath`, reprobuild-pm
            # issue 2026-11-15-windows-repro-engine-does-not-compile-service-floor-calls-posix-realpath)
            # fails `just lint` instead of the Windows build. A variable and not
            # `packages`: on PATH its binutils and `cc` would shadow the host
            # toolchain's.
            REPRO_WINDOWS_CC = "${pkgs.pkgsCross.mingwW64.stdenv.cc}/bin/${pkgs.pkgsCross.mingwW64.stdenv.cc.targetPrefix}gcc";
            CODETRACER_PINNED_SRC = "${codetracerSrc}/src";
            REPRO_CT_TEST_RUNNER_SRC = reprobuild-ct-test-runner-src;
            REPRO_TEST_ADAPTERS_SRC = "${reprobuild-test-adapters-src}/src";
            TEST_CERTIFICATES_TOOLS_SRC = "${test-certificates-tools-src}/src";
            REPROBUILD_USE_SYSTEM_HASH_LIBS = "1";
            RUNQUOTA_SRC = runquota-src;
            # Read by RUNQUOTA'S ``config.nims``, not by ours.
            #
            # ``RUNQUOTA_SRC`` above serves the compile reprobuild does itself,
            # which reaches only runquota's client-side libraries. But several
            # entry points in this shell build runquota's DAEMON, in runquota's
            # own checkout, with runquota's own build files:
            # ``scripts/run-m23-benchmark.sh`` and ``scripts/run_tests.sh`` both
            # run ``just build`` there when ``build/bin/runquotad`` is absent,
            # and the Justfile's runquota-facing integration recipes do the same.
            # That build compiles ``runquota_stats_table``, which imports
            # ``shm_lease/anchor``, and runquota's ``config.nims`` resolves it
            # from this variable (falling back to a ``../nim-shm-lease``
            # sibling, which no CI layout of ours provides). Without it the
            # daemon build stops at ``cannot open file: shm_lease/anchor`` and
            # takes the benchmark suite down with it.
            #
            # THE VALUE IS RUNQUOTA'S OWN PIN, reached through its flake rather
            # than restated here, for the same reason ``runquotaTools`` delegates
            # to ``runquota-src.packages.<system>.default``: a second pin of the
            # same dependency is a second thing to bump, and the two would
            # eventually disagree about which revision runquota builds against.
            # Nothing here needs updating when runquota moves its pin.
            SHM_LEASE_SRC = "${runquota-src.inputs.nim-shm-lease}/src";
            SQLITE_PREFIX = pkgs.sqlite.out;
            XXHASH_PREFIX = pkgs.xxHash;
            # Same contract as SQLITE_PREFIX/XXHASH_PREFIX above, and the same
            # value the installed wrapper already `--set-default`s: it is how
            # `reproLibPathFlags` (libs/repro_interface_artifacts) finds the
            # clingo lib dir for the `-L` + `-Wl,-rpath` it puts on the
            # interface-extract / provider compile.
            #
            # It was the ONLY one of that family missing from this shell, and
            # LD_LIBRARY_PATH above does not stand in for it: on darwin dyld
            # ignores LD_LIBRARY_PATH entirely, and `repro_solver` names its
            # dynlib `@rpath/libclingo.dylib` precisely so LC_RPATH is what
            # resolves the module-init dlopen. Without the rpath the extract
            # runner reprobuild compiles for a project aborts before `main`
            # with `could not load: @rpath/libclingo.dylib`, failing every
            # build that extracts an interface — `t_ext_repro_action_rows`
            # (M17) and `t_stats_reads_shared_store` (M18) among them, which
            # left two milestone gates unrunnable in the sanctioned shell.
            # The store-wide `*-clingo-*` scan in `nixPrefix` is a last-resort
            # fallback for hosts with no prefix at all; it is not a substitute
            # for naming the clingo this shell actually provides.
            CLINGO_PREFIX = pkgs.clingo;
            # LLVM's libunwind, beside the libgcc that the C toolchain already
            # supplies — the SECOND unwinder the HLX-OQ-4 gate needs.
            #
            # `__register_frame` exists in both and they disagree about its
            # argument (measured 2026-09-17: libgcc accepts both a whole
            # `.eh_frame` and a bare FDE; LLVM libunwind accepts only the FDE
            # and refuses a section start with "FDE is really a CIE"). Proving
            # the provider's runtime detection therefore needs a process linked
            # EACH way, and `tests/e2e/hcr-linux-unwind/` builds both from this
            # prefix.
            #
            # It is a named prefix rather than an entry in `packages` below on
            # purpose, and the reason is not style. Adding it to `packages`
            # would put its `dev` output on NIX_CFLAGS_COMPILE, and that output
            # ships its own `unwind.h` — which would then be `-isystem`'d ahead
            # of GCC's for EVERY compile in this shell. One gate's link input is
            # not worth changing what the whole shell's `#include <unwind.h>`
            # resolves to. Same contract as SQLITE_PREFIX / CLINGO_PREFIX above.
            REPRO_HCR_LLVM_LIBUNWIND = pkgs.llvmPackages.libunwind;
            # For the JVM convention fixtures (Maven / Gradle / bare javac), as
            # the Windows `devEnv:` sets it for the same fixtures.
            JAVA_HOME = pkgs.jdk21.home;
            packages = [
              # See `conventionTestToolchains` above.
              conventionTestToolchains
              runquotaTools
              # ``ct-test`` — CodeTracer's cross-language test driver. On PATH
              # so `ct-test test discover|run` is available in the dev shell
              # without a hand build. Nothing in reprobuild's own build or test
              # path consumes it yet; wiring it into scripts/run_tests.sh is a
              # separate, later step. One thing to know before relying on it:
              # it is whatever CodeTracer is pinned to, not whatever is
              # in a sibling checkout. Changes made in a local codetracer tree
              # reach this binary only once they are pushed and the pin is
              # bumped (or ``codetracer-src`` is overridden for the session).
              #
              # ``test run`` is safe at any ``--threads`` value on this pin. An
              # earlier pin aborted during teardown once a run used 21 or more
              # workers — a heap-lifetime bug in CodeTracer's
              # ``run_orchestration.runUnits``, where worker-allocated results
              # were freed after their threads had exited. It is fixed at the
              # source by that module's ``ResultHandoff``, and the pin is now
              # past the fix. Any ``--threads`` cap set because of it can go;
              # such a cap never made anything safe in the first place.
              ctTestTools
              pkgs.just
              nimFork
              # Used by the ct-build CI step to bake reprobuild's runtime library
              # dirs (clingo + zstd) into the bootstrapped `repro`'s RPATH, so it
              # resolves its dlopen()s when run inside CodeTracer's dev shell.
              pkgs.patchelf
              pkgs.cmake
              # `t_autotools_configure_tools` generates a real `configure`
              # with Autoconf from the suite's own environment. The lint
              # hook's PATH below lists it as well, but the suite runs here.
              pkgs.autoconf
              # The version-bump helper and its regression invoke Perl.
              pkgs.perl
              # A BLAKE3-pinned fetch edge checks its digest with `b3sum`;
              # t_fetch_values_are_never_shell_text runs the real one (SEC-866:
              # `b3sum -c --status` is a usage error, so only a real run
              # catches a wrong flag).
              pkgs.b3sum
              pkgs.pkg-config
              pkgs.nix
              # git, from THIS flake's nixpkgs — the same evaluation the
              # libraries below and `LD_LIBRARY_PATH` above come from.
              #
              # Not a convenience. Every developer machine already has a `git`
              # somewhere on PATH, and that is exactly the problem: this shell
              # hands its subprocesses process-global LOADER STATE, and a `git`
              # the shell does not provide is a binary that state was never
              # meant for. Two independent channels carry it — the exported
              # `LD_LIBRARY_PATH` (consulted before any DT_RUNPATH, so a shell
              # library shadows the copy a foreign binary was linked against)
              # and the `LD_PRELOAD` of `build/lib/librepro_monitor_shim.so`
              # that automatic monitoring injects into every process a build
              # action starts. Both put this nixpkgs' glibc into whatever git
              # is on PATH.
              #
              # Measured on the host that motivated this: an ambient
              # `~/.nix-profile` git on glibc-2.40-66 against this shell's
              # glibc-2.42-61. The older `libc.so.6` does not define
              # `GLIBC_ABI_DT_X86_64_PLT`, which the newer `libdl.so.2` /
              # `libpthread.so.0` / `libm.so.6` / `librt.so.1` require, so:
              #
              #   * `git-remote-https` aborted on every https fetch, clone and
              #     PUSH from this shell (channel: LD_LIBRARY_PATH), and
              #   * `git` itself would not start inside a `test_execute` action
              #     (channel: LD_PRELOAD), which took away
              #     `repro build '.#test#<name>'` for every git-using test —
              #     the loop for iterating on one test at a time.
              #
              # Reprobuild shells out to git for its own work (`repro sync`,
              # `repro workspace pull`, the clone pass of `repro workspace init`
              # and `repro branch`, the publication probe the pre-push gate
              # runs), so a shell that injects loader state and does NOT supply
              # git is a shell that has broken its own tooling and cannot see
              # that it did. `scripts/check_dev_shell_env.sh` refuses that
              # state; this line is what satisfies it.
              #
              # Do not "fix" the same class by trimming LD_LIBRARY_PATH: the
              # entries there serve `dlopen`s by bare soname that the
              # `.rodata`-bake guard in `config.nims` deliberately leaves
              # unresolved (a hand `nim c -d:ssl` in this shell aborts with
              # `could not load: libcrypto.so(...)` the moment openssl leaves
              # the path), and it would not touch the LD_PRELOAD channel at all.
              pkgs.git
            ]
            # `ssh-keygen`, from this flake's nixpkgs, for the same reason as
            # `pkgs.git` above: reprobuild runs it itself. Test certificates
            # are signed and verified with `ssh-keygen -Y sign` /
            # `ssh-keygen -Y verify`, and the certificate signer mints its
            # per-worker signing CA and one-issuance keys with it, all
            # resolved on PATH. A host `ssh-keygen` links `libcrypto.so.3`, and
            # `LD_LIBRARY_PATH` above hands it this shell's OpenSSL instead of
            # the host's. Measured on an Ubuntu CI runner (glibc 2.35):
            # `/usr/bin/ssh-keygen` died before `main` with "version
            # `GLIBC_2.38' not found (required by .../openssl-3.6.1/lib/
            # libcrypto.so.3)", so the signer could mint no CA and every
            # certificate-signing test failed.
            #
            # Only `ssh-keygen`, not all of `pkgs.openssh`: `ssh` on PATH would
            # shadow the contributor's own client and its configuration, and
            # nothing in reprobuild runs it. Linux only, because the
            # `LD_LIBRARY_PATH` channel is: dyld does not consult it for a
            # system binary, and macOS's own `ssh-keygen` is fine there.
            # `ssh-keygen` is in `DEV_SHELL_SUBPROCESS_TOOLS`
            # (`scripts/lib/dev_shell_overrides.sh`), so on a host whose own
            # `ssh-keygen` cannot take this shell's libraries, dropping this
            # line fails the one-glibc check in `just lint`.
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [
              (pkgs.runCommand "dev-shell-ssh-keygen-${pkgs.openssh.version}" { } ''
                mkdir -p "$out/bin"
                ln -s ${pkgs.openssh}/bin/ssh-keygen "$out/bin/ssh-keygen"
              '')
            ]
            ++ [
              pkgs.libsodium
              pkgs.boost
              pkgs.libgit2
              pkgs.libarchive
              pkgs.nlohmann_json
              pkgs.pcre2
              # pcre (v1), and it is NOT a duplicate of pcre2 above. The two
              # are different libraries with different sonames, and this shell
              # needs both for different consumers.
              #
              # The LINK requirement comes from gosti, whose serial-console
              # matcher (src/gosti/serial.nim) is built on Nim's `std/re`
              # — a PCRE **1** binding — and pins the dependency into the ELF
              # with `{.passL: "-Wl,--no-as-needed -lpcre -Wl,--as-needed".}`.
              # reprobuild's R2/R9 boot gates
              # (tests/integration/t_r2_iso_boot.nim and t_r9_systemd_boot.nim)
              # `import gosti` whenever the optional sibling checkout is
              # present (config.nims' `gostiAvailable`), so their `nim c`
              # link line carries `-lpcre`. gosti supplies the matching
              # `-L` from ITS OWN config.nims via `pcre-config --libs`, and that
              # file governs builds rooted in gosti only — a build rooted
              # here reads reprobuild's config.nims instead and never sees it.
              # The `-L` therefore has to come from this shell's NIX_LDFLAGS,
              # exactly as the OpenSSL `-L` does for the `-d:ssl` test edges
              # (see scripts/generate_test_edges.nim's `needsSslDefine`).
              # Without this line `repro build .#test-builds` ends with
              # `ld: cannot find -lpcre` on precisely those two binaries and
              # `just test` cannot reach its execution phase at all.
              #
              # Note that `pkgs.pcre` already appears in LD_LIBRARY_PATH above,
              # and that entry does NOT stand in for this one: LD_LIBRARY_PATH
              # is consulted by the loader at run time and never by `ld` at
              # link time. Both are needed, for the two different phases.
              #
              # This mirrors gosti's own flake, which lists `pkgs.pcre` in
              # `buildInputs` (and `pkgs.pcre.dev`, for `pcre-config`, on the
              # lint hook's PATH) for the same library. Listing it here also
              # puts `pcre-config` on PATH, which is what gosti's
              # config.nims hard-fails without.
              pkgs.pcre
              pkgs.ninja
              pkgs.clang
              # Real debuggers. These are test INPUTS for the HCR Linux
              # provider's unwinding/debugger gates
              # (tests/e2e/hcr-linux-unwind/), not developer convenience — and
              # before this line neither existed on any developer host, in this
              # flake, or in CI.
              #
              # The provider registers a relocated `.eh_frame` with the process
              # unwinder and an ELF `ET_REL` symfile with the GDB JIT
              # interface. The only way to show that either worked is to ask a
              # real debugger for a backtrace through a patched function and
              # read what it says. `allowed_mocks: none` on all three gates, so
              # a harness that greps a fabricated backtrace would prove
              # nothing, and a harness that skips on a missing debugger is a
              # silent self-pass. Both debuggers are listed because they read
              # the SAME registrations through different code: GDB parses the
              # JIT symfile itself and is the strict one about a malformed ELF,
              # while LLDB reaches it through its JITLoaderGDB plugin.
              pkgs.gdb
              pkgs.lldb
              pkgs.curl
              pkgs.libblake3
              pkgs.openssl
              pkgs.p7zip
              pkgs.sqlite
              pkgs.xxHash
              pkgs.zip
              # The read side of `zip`. Tool provisioning extracts `.zip` and
              # `.conda` archives with `unzip` on POSIX (`resolveZipExtractor`),
              # and the tests that WRITE such an archive with `zip` above then
              # need it to read it back; with only the writer present they fail
              # with "no zip extractor available" instead of skipping.
              pkgs.unzip
              pkgs.zlib
              pkgs.nixfmt-rfc-style
              pkgs.repomix
              pkgs.pre-commit
              # The other hook manager the workspace's dev shells install
              # with; the hooks-ensure integration tests drive the real
              # tool rather than a stand-in.
              pkgs.prek
              pkgs.shellcheck
              # Validates .github/workflows/ the way GitHub does, via
              # scripts/check_workflows.sh in `just lint`. Actions expression
              # syntax lives inside YAML scalars, so a YAML parser cannot see a
              # malformed expression -- and a workflow GitHub rejects at load
              # time produces a failure run with no jobs and no annotation.
              pkgs.actionlint
              pkgs.shfmt
              pkgs.typos
              # Spec-Implementation M2a: clingo for the repro_solver
              # ASP bindings. Ships the `clingo` CLI tool and the
              # libclingo.so shared library + <clingo/clingo.h> headers
              # the Nim bindings dlopen and pass to the compiler.
              pkgs.clingo
              # Test-suite runtime tools: the M6 native-shell-hook gate
              # (tests/e2e/dev-env/t_e2e_native_shell_hooks.nim) requires real
              # zsh + fish binaries on PATH (their `nix build nixpkgs#…`
              # fallback can't resolve the registry in the pure-flake CI shell).
              # node is also the tree-sitter generator's JavaScript runtime
              # (below). (Safe now that the test runner isolates git config —
              # adding shells no longer perturbs the gpg-signing tests.)
              pkgs.nodejs
              # The typed tree-sitter generation controls execute the real
              # generator, including JavaScript grammar evaluation via node.
              pkgs.tree-sitter
              pkgs.zsh
              pkgs.fish
              # The Nushell hook gate
              # (tests/e2e/dev-env/t_e2e_shell_hook_nushell_activates.nim)
              # runs the hook in a real nu.
              pkgs.nushell
            ]
            # libbpf for the CodeTracer `ct` build: CodeTracer's
            # native monitor under src/ct/bpf_monitor_native.nim and
            # src/ct/libbpf_wrapper.nim include <bpf/libbpf.h>, which is
            # gated by Linux. macOS doesn't ship libbpf, so don't drag
            # it into the dev shell there.
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [
              # Run the real .NET ZIP regression cases on Linux too. Windows
              # extraction still uses its declared operating-system runtime.
              pkgs.powershell
              pkgs.libbpf
              # M9.R.54: the reproos-image recipe's ``runtimeDeps`` list
              # (recipes/reproos-image/repro.nim) enumerates 35 host
              # tools the build-reproos-image.sh driver invokes.  Under
              # ``defaultToolProvisioning "path"`` the M9.N Batch B
              # resolver probes each name against the host PATH at
              # build-plan time and hard-fails on the first miss with
              # ``tool-resolution failed: <name> requested by uses ...``.
              # A typical NixOS interactive PATH already carries
              # coreutils / util-linux / rsync / mkfs.* etc., but is
              # missing qemu-{img,nbd}, grub-install / grub-mkconfig
              # (grub2), and modprobe / rmmod / lsmod (kmod).  Wiring
              # them into the dev shell makes ``nix develop`` /
              # ``.envrc``-loaded shells sufficient for
              # ``./build/bin/repro build recipes/reproos-image`` with
              # no ad-hoc ``nix-shell -p qemu grub2 kmod`` wrap.
              #
              # These are Linux-only: qemu-nbd is a Linux kernel-module
              # bridge, grub-install writes MBR/EFI blocks, and modprobe
              # /rmmod /lsmod talk to the Linux kmod interface.  macOS
              # /Windows operators don't build reproos-image so the
              # cost of pulling these in there wouldn't buy anything.
              #
              # ``grub2_efi`` (not plain ``grub2``): the reproos-image
              # target is an EFI-bootable qcow2 (``grub-install
              # --target=x86_64-efi``), and nixpkgs splits the grub
              # module output — ``pkgs.grub2`` ships only the
              # ``i386-pc`` (BIOS) modules, so ``grub-install
              # --target=x86_64-efi`` fails with ``modinfo.sh doesn't
              # exist``.  ``pkgs.grub2_efi`` carries the ``x86_64-efi``
              # module tree; validated end-to-end in the M9.R.54 Phase
              # B build (grub-install reached ``modinfo.sh`` search
              # only after the switch to ``grub2_efi``).
              pkgs.qemu
              # The add-on VM gates' restricted-guest mirror relay
              # (`tests/e2e/addon/addon_testbed.nim`, `relayPort`): a guest
              # booted with QEMU `restrict=on` reaches the time-shifted
              # snapshot mirror only through a `guestfwd` that runs
              # `socat STDIO TCP:127.0.0.1:<port>`, and
              # `scripts/run_addon_gate.sh` refuses to start without it.
              pkgs.socat
              pkgs.grub2_efi
              pkgs.kmod
              # ReproOS add-on mode A16 (`repro infra image`, spec §6.5.2):
              # the image command writes filesystems inside an image file
              # without mounting them -- ext4 with e2fsprogs' `debugfs`,
              # `e2fsck` and `resize2fs`, FAT with `mtools` -- and decompresses
              # `.img.xz` upstream images with `xz`. They are build-host
              # tools of the command and of its gates
              # (e2e_addon_zero_touch_image_synthesis_boots_converged).
              pkgs.e2fsprogs
              # ``fuse2fs``, with ``mkfs.ext4`` from e2fsprogs above:
              # t_addon_floor_round11 builds a small ext4 image and mounts it
              # as the user, to show that a directory removed and made again
              # at the same path, which ext4 gives the same inode number, is
              # told apart by its birth time. Without them that test fails.
              pkgs.e2fsprogs.fuse2fs
              pkgs.mtools
              # ReproOS attestation boot gates: they boot a
              # disk image under QEMU through gosti's
              # QemuBootBackend and assert on its serial console.  The
              # gates themselves live in their owning repositories --
              # gosti (tests/integration/t_boot_smoke_harness_*.nim)
              # and reproos (tests/test_reproos_image_boot_smoke.nim) --
              # but this is the shell much of the campaign's tooling runs
              # in, so it must be able to host a boot.  Two host inputs
              # were missing:
              #
              #   * ``OVMF.fd`` -- the edk2 firmware pair.  The image
              #     under test is UEFI (``uefi-ext4``), so a Gen-2 boot
              #     needs an OVMF_CODE.fd loader plus an OVMF_VARS.fd
              #     NVRAM template.  It carries no binaries; it is here
              #     so the pair is realised in the store, and the
              #     shellHook below names it through GOSTI_OVMF_CODE /
              #     GOSTI_OVMF_VARS rather than leaving the harness to
              #     glob /nix/store for whatever it finds.
              #   * ``swtpm`` -- the software TPM 2.0 emulator that
              #     backs QEMU's ``-tpmdev emulator``.  Attaching a
              #     vTPM to the libvirt backend is what lets the
              #     attestation gates read PCRs out of the guest;
              #     without swtpm on PATH those gates cannot run at
              #     all.
              pkgs.OVMF.fd
              pkgs.swtpm
              # Host tools that unit gates drive for real and that a CI
              # runner's service PATH does not carry (a developer's NixOS
              # PATH usually does, which is how their absence went unseen):
              #
              #   * ``ip`` and ``nft`` -- the add-on egress observer's table
              #     is loaded into a private network namespace and read back
              #     (libs/repro_addon/tests/t_addon_egress_observer.nim).
              #   * ``llvm-objcopy`` -- the installed prefix strips bundled
              #     libraries with it (``LlvmObjcopyDebugStrip``; repro.nim
              #     declares it for ``.#prefix``), and
              #     t_installed_prefix_assembly_is_recorded runs that strip
              #     and fails a gate run without it. Only that one binary:
              #     the rest of ``pkgs.llvm``'s bin/ is not wanted on PATH.
              #   * ``strace`` -- scripts/write_helper_deps.sh traces each
              #     helper's compile to list its staticRead inputs and C
              #     headers, and writes no list without it, so `just build`
              #     fails and the tests refuse the helper binaries. It is the
              #     strace that path mode resolves for repro.nim's
              #     `nativeBuildDeps:` entry too (the helper-list edge of
              #     `repro build .#apps`), so the graph takes this pinned
              #     one, not the host's.
              pkgs.iproute2
              pkgs.nftables
              pkgs.strace
              (pkgs.runCommand "llvm-objcopy" { } ''
                mkdir -p $out/bin
                ln -s ${pkgs.llvm}/bin/llvm-objcopy $out/bin/llvm-objcopy
              '')
            ];
            shellHook =
              let
                # The org pin's engine (`anchor`, `<out>/bin/reprobuild`) and
                # the installable that builds it. The cargo shim and the hook
                # check below both compare the hooks' recorded anchor with it.
                pinnedEngine = import ./nix/reprobuild-pin-anchor.nix
                  metacraft-github-actions.pins pkgs.stdenv.hostPlatform.system;
                pinnedEngineArgs = "${pkgs.lib.escapeShellArg pinnedEngine.anchor} ${pkgs.lib.escapeShellArg pinnedEngine.installable}";
                hookAnchorLib = "REPRO_HOOK_ANCHOR_LIB=${./scripts/lib/hook_anchor.sh}";
              in
              siblingCheckoutSourcesHook + ''
              # The cargo shim (reprobuild `repro-cargo-shim`, installed as
              # libexec/repro-cargo-shim/cargo beside the `repro` that ships it) records which
              # units of the target directory a build keeps live, so the daily `repro cargo gc`
              # can free the rest; without a recorded live set gc never touches a target
              # directory. reprobuild docs/cargo-gc.md.
              # The shim is taken from the engine this checkout's managed hooks are
              # anchored to, and only when that anchor IS the org pin's engine
              # (scripts/anchored-engine-prefix.sh reads the anchor from the hook file
              # and compares it with the pinned anchor exactly), never from whichever
              # `repro` PATH finds and never from a foreign anchor (SEC-1015). Otherwise
              # there is no shim, and the script says why, with the repair command.
              # Only on Linux until the shim is verified on macOS; REPRO_CARGO_SHIM_DIR
              # names the directory explicitly and opts in on any host.
              # REPRO_CARGO_RECORD=0 switches recording off at run time.
              _cargo_shim_dir="''${REPRO_CARGO_SHIM_DIR:-}"
              if [ -z "$_cargo_shim_dir" ] && [ "$(uname -s)" = Linux ]; then
                if _cargo_shim_prefix="$(PATH=${pkgs.git}/bin:${pkgs.coreutils}/bin:${pkgs.gnugrep}/bin:$PATH \
                     ${hookAnchorLib} ${pkgs.bash}/bin/bash ${./scripts/anchored-engine-prefix.sh} \
                     "$PWD" ${pinnedEngineArgs})"; then
                  _cargo_shim_dir="$_cargo_shim_prefix/libexec/repro-cargo-shim"
                  if [ ! -x "$_cargo_shim_dir/cargo" ]; then
                    echo "warning: no cargo shim: the pinned engine $_cargo_shim_prefix ships none; 'repro cargo gc' will not see this shell's builds. Set REPRO_CARGO_SHIM_DIR to use one explicitly." >&2
                  fi
                fi
              fi
              if [ -x "$_cargo_shim_dir/cargo" ]; then
                export PATH="$_cargo_shim_dir:$PATH"
              fi
              unset _cargo_shim_dir _cargo_shim_prefix

              # Consumers may borrow this toolchain with `nix develop PATH`.
              # Its repository checks belong only to a Reprobuild checkout.
              if PATH=${pkgs.git}/bin:$PATH \
                  REPRO_GIT_HOOK_ENV_LIB=${./scripts/lib/git_hook_env.sh} \
                  ${pkgs.bash}/bin/bash ${./scripts/is_reprobuild_checkout.sh}; then
              # The committed .pre-commit-config.yaml is the pre-commit hook,
              # run by the flake's pre-commit: the flake provides the tools, the
              # committed config provides the rules. git-hooks.nix's own
              # installer cannot be used here: it refuses to replace a
              # committed config and then installs nothing, so commits would
              # skip the repository's checks without a word. Under a Reprobuild
              # dispatcher the script chains the hook as `<hook>.repro-local`
              # and never touches the dispatcher itself.
              #
              # Never fails the shell: a dev shell that refuses to open
              # because a hook could not be written is worse than the drift.
              # It does, however, say so loudly.
              PATH=${pkgs.git}/bin:$PATH ${pkgs.bash}/bin/bash \
                ${./scripts/install-git-hooks.sh} ${pkgs.lib.getExe pre-commit-check.config.package} || \
                echo "warning: the pre-commit hook was not installed; run 'bash scripts/install-git-hooks.sh <pre-commit>' by hand and read its diagnostic." >&2
              # CHECK the Reprobuild-managed hooks on every entry (SEC-1015)
              # against the org pin's engine: a missing or displaced stage, or
              # an anchor that is missing, foreign or gone, is said in one
              # warning with the repair command. The check runs no repro and
              # writes no file, so entering a shell never changes the managed
              # hooks or which build they run; only an explicit
              # `hooks ensure --re-anchor` does. Shell entry is not write-free:
              # at the top level of a Reprobuild main checkout (in a linked
              # worktree, which shares the main checkout's hooks directory, it
              # writes no hook file and only reports) the installer above
              # (re)writes the pre-commit framework's hooks, one per
              # `default_install_hook_types` stage (pre-commit, pre-push), as
              # `<stage>.repro-local` beside a Reprobuild dispatcher or as
              # `<stage>` where no dispatcher holds the slot, only over a file
              # it or pre-commit/prek generated, and it restores a
              # .pre-commit-config.yaml left as a /nix/store symlink from
              # HEAD. It never writes a dispatcher, a `.repro-managed` body or
              # an anchor. The check's non-zero status never fails the shell.
              ${hookAnchorLib} ${pkgs.bash}/bin/bash ${./scripts/assert-managed-hooks.sh} \
                "$PWD" ${pinnedEngineArgs} || :
              fi
            ''
            + pkgs.lib.optionalString pkgs.stdenv.isLinux ''
              # ReproOS attestation: name the exact edk2 firmware pair the
              # boot gates should use. gosti's firmware resolver
              # (src/gosti/firmware.nim) reads these two variables ahead
              # of any conventional path, and its last-resort fallback is a
              # /nix/store glob whose winner is the lexically greatest store
              # hash -- i.e. not a stable choice. Pinning the pair to this
              # shell's own OVMF means a boot gate asserts against the
              # firmware the flake pins rather than whatever a prior GC root
              # happened to leave behind. Respects an operator override.
              export GOSTI_OVMF_CODE="''${GOSTI_OVMF_CODE:-${pkgs.OVMF.fd}/FV/OVMF_CODE.fd}"
              export GOSTI_OVMF_VARS="''${GOSTI_OVMF_VARS:-${pkgs.OVMF.fd}/FV/OVMF_VARS.fd}"
              # RDMF cross-implementation conformance
              # (libs/repro_deploy_agent/tests/
              # t_rdmf_v3_cross_implementation_conformance.nim): the Python
              # producer it runs imports `cryptography` at load, and the
              # test's default interpreter, the ambient `python3`, has no
              # such package on a CI runner, so every case skipped there.
              # Name an interpreter that has it. Exported by path rather than
              # added to `packages`: a second `python3` ahead on PATH would
              # change the interpreter of every other script this shell runs.
              # Respects an operator override.
              export RDMF_PYTHON="''${RDMF_PYTHON:-${
                pkgs.python3.withPackages (p: [ p.cryptography ])
              }/bin/python3}"
            '';
          };

          # Minimal CI shell for the get.reprobuild.com static-site deploy
          # (.github/workflows/deploy-get.yml). It provides FLAKE-PINNED wrangler
          # — resolved through this flake's nixpkgs (flake.lock), not an ad-hoc
          # `npx wrangler` download or an uncached `nix run nixpkgs#wrangler` —
          # plus the POSIX tools get/build-get.sh needs to assemble get/dist/.
          #
          # It deliberately does NOT inherit the heavy default toolchain shell
          # above: the deploy only copies static files and runs `wrangler pages
          # deploy`, so pulling in the Nim/Rust/clingo closure would make the
          # deploy job slower and more fragile for no benefit. The self-hosted
          # eph-linux-x64 runners ship no node/npx, which is exactly why the
          # deploy runs wrangler from here rather than via cloudflare/*-action.
          #
          # The user-documentation deploy (.github/workflows/deploy-docs.yml)
          # uses the same shell: wrangler to publish, git and python3 to check
          # out the isonim-docs framework at the revisions its repro.lock
          # names (scripts/build_user_docs.sh fetch). The site itself is built
          # in isonim's own development shell, not here.
          devShells.ci = pkgs.mkShell {
            packages = [
              pkgs.wrangler
              pkgs.bash
              pkgs.coreutils
              pkgs.git
              pkgs.python3
            ];
          };

          # A lean shell for building Reprobuild and running the package recipe
          # tests (`just test-package <name>` in reprobuild-packages): the Nim
          # toolchain, clingo, just, `repro` itself and the sibling sources
          # the build and the tests compile against.
          #
          # It leaves out what `devShells.default` carries for the rest of the
          # suite: the cross-language convention-test toolchains (GHC, Swift,
          # .NET, the JDK, OCaml, Zig, several LLVMs), the VM and boot tooling
          # (QEMU, OVMF, swtpm, grub), the Windows cross compiler and the
          # interactive extras. Those make the default shell about 19 GiB;
          # this one is a fraction of that, which matters wherever the shell
          # has to be fetched before work starts.
          #
          # The variables are taken from `devShells.default` rather than
          # repeated, so the two shells cannot drift apart on what a sibling
          # source or a library prefix is. The shell hook is the same sibling
          # re-pointing the default shell starts with (see
          # `siblingCheckoutSources`); the git-hook installation stays in the
          # default shell, where development happens.
          devShells.slim =
            let
              full = inputs.self.devShells.${system}.default;
            in
            pkgs.mkShell {
              inherit (full)
                OPENSSL_LIBDIR
                BLAKE3_PREFIX
                NIMCRYPTO_SRC
                BEARSSL_SRC
                STACKABLE_HOOKS_SRC
                CODETRACER_TRACE_FORMAT_NIM_SRC
                IO_MON_SRC
                SHM_GSET_SRC
                CLI_SPEC_SRC
                ENTRYPOINTS_SRC
                EXEC_PROTOCOLS_SRC
                CONFUTILS_SRC
                REPRO_LINUX_UAPI_INCLUDE
                CODETRACER_PINNED_SRC
                REPRO_CT_TEST_RUNNER_SRC
                REPRO_TEST_ADAPTERS_SRC
                TEST_CERTIFICATES_TOOLS_SRC
                REPROBUILD_USE_SYSTEM_HASH_LIBS
                RUNQUOTA_SRC
                SHM_LEASE_SRC
                SQLITE_PREFIX
                XXHASH_PREFIX
                CLINGO_PREFIX
                ;
              # The libraries the binaries dlopen at run time; see the comment
              # on the default shell's LD_LIBRARY_PATH.
              LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [
                pkgs.clingo
                pkgs.zstd
                pkgs.openssl
                pkgs.pcre
              ];
              packages = [
                reprobuild
                nimFork
                pkgs.just
                pkgs.git
                pkgs.clingo
                pkgs.sqlite
                pkgs.openssl
                pkgs.zstd
                pkgs.pcre
                pkgs.libblake3
                pkgs.xxHash
                pkgs.pkg-config
                pkgs.patchelf
                pkgs.curl
              ];
              shellHook = siblingCheckoutSourcesHook;
            };
        };
    };
}
