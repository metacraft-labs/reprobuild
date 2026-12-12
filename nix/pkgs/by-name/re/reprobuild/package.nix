# The reprobuild build system, in nixpkgs `pkgs/by-name/` form.
#
# ONE DERIVATION, TWO SOURCE-PROVISIONING STRATEGIES. This file is the single
# definition of the reprobuild derivation. A nixpkgs consumer gets it through
# the by-name resolver with every source argument defaulting to an ordinary
# fixed-output `fetchFromGitHub`; reprobuild's own `flake.nix` gets the SAME
# derivation through `pkgs.callPackage`, overriding each source argument with
# the corresponding flake input so `--override-input` and the `.envrc` sibling
# overrides keep working. Before this, `flake.nix` and this file each carried
# their own copy of the build and the copies had drifted badly — this one was
# still on version 0.1.0, `nim2` instead of the fork, `rev = "main"` (a retired
# branch, and a moving ref in a fixed-output fetch), and three of the thirteen
# source inputs the build actually needs.
#
# Distribution-And-Packaging §9 / M4: "Add a `reprobuild` package to the
# `metacraft-labs/nixpkgs` fork, packaged for eventual upstream submission
# (respecting nixpkgs conventions; reuse the flake derivation's wrapper/RPATH
# logic)."
#
# UPSTREAM-SUBMISSION STATUS — read `../../../../README.md` before assuming this
# is ready for a nixpkgs PR. In short: everything here is nixpkgs-legal
# (fixed-output fetches, no network at build time, no flake plumbing, no
# vendored binaries), but the `nimFork` dependency — a from-source build of an
# unreleased Nim compiler fork — is a genuine reviewer objection that packaging
# cannot paper over.
{
  lib,
  stdenv,
  callPackage,
  fetchFromGitHub,
  just,
  makeWrapper,
  installShellFiles,
  symlinkJoin,
  patchelf,
  python3,
  bash,
  coreutils,
  file,
  fixDarwinDylibNames,
  darwin,
  libblake3,
  xxhash,
  sqlite,
  openssl,
  zstd,
  clingo,
  # Runtime package from the same RunQuota revision as runquotaSrc. Required
  # explicitly for standalone callPackage consumers: an absent default must
  # not silently select an older ambient daemon without parent-death support.
  runquotaTools,

  # The Nim toolchain: the metacraft-labs/nim fork (Nim 2.3.1 devel), built from
  # source. See ./nim-fork.nix for why the stock nixpkgs `nim` cannot be used.
  nimFork ? callPackage ./nim-fork.nix { },

  # The flake supplies its pinned bundle. A nixpkgs-style build uses the same
  # shared derivation from the pinned source, without depending on flake APIs.
  macosTools ? if stdenv.isDarwin then callPackage "${macosToolsSrc}/package.nix" { } else null,
  # This fixed evaluation-time fetch permits importing the shared recipe
  # without import-from-derivation; the payload is the same pinned source.
  macosToolsSrc ? builtins.fetchTarball {
    url = "https://github.com/metacraft-labs/stackable-hooks-macos-tools/archive/1ad378d58776ec9b6cc73e1c27b8e53c15676f03.tar.gz";
    sha256 = "sha256-l4rPNg0DzGmaNpBpCFGTM6qFAg2Og0HCA5X/yny0/R0=";
  },

  # ── Sources ────────────────────────────────────────────────────────────────
  # Every entry mirrors a pin of the `flake.lock` of the commit `src` (below)
  # names -- NOT of the tree this file sits in, whose lock moves on every
  # sibling pin refresh -- and the flake check `nixpkgs-package-src-sync`
  # fails when one does not (rev, and the hash where the lock records a
  # `narHash`). The defaults change only when `src` moves; move `version`
  # and every entry with it. The hash is that lock's `narHash`, or
  # `nix flake prefetch --json github:<owner>/<repo>/<rev>`'s `hash`
  # (`fetchFromGitHub` and the flake's github fetcher produce the same store
  # path for the same revision).
  #
  # An entry for a source input added AFTER the `src` commit (its lock has no
  # such node yet) mirrors this tree's `flake.lock` instead, and the check
  # holds it to that until the next release snapshot moves `src` past it.
  # `repro lock update` moves that lock and not this file, so `just lint`
  # holds such an entry to it as well (scripts/check_package_nix_pending_sources.py).
  # The metacraft-labs/nixpkgs fork must map such an input in its `pins.json`
  # when it syncs the first release that carries it (nix/README.md).
  #
  # `src` and `version` are deliberately NOT arguments: `callPackage` fills an
  # argument from the package set whenever the set HAS that name, default or no
  # default, and nixpkgs does have a `src` attribute (a throw that renames it to
  # `simple-revision-control`). A `src ? …` argument therefore blows up on any
  # nixpkgs revision carrying that alias. reprobuild's flake overrides both
  # through `overrideAttrs`, which is the idiom nixpkgs expects anyway, and the
  # `finalAttrs` self-reference below picks the override up.
  nimcryptoSrc ? fetchFromGitHub {
    owner = "cheatfate";
    repo = "nimcrypto";
    rev = "69eec0375dd146aede41f920c702c531bfe89c6b";
    hash = "sha256-Z6oaGzRiai/hLdudDb/VP6euoiEKG6T4sivucfmdFyM=";
  },
  # Submodules=1 pulls bearssl/csources (the upstream BearSSL C tree
  # nim-bearssl wraps); without it the bindings compile but link-fail.
  bearsslSrc ? fetchFromGitHub {
    owner = "status-im";
    repo = "nim-bearssl";
    rev = "9a4eed052abbded2d94feaf3f5bbd95a30ec4671";
    fetchSubmodules = true;
    hash = "sha256-igLvQSJWDL6Gq+pXGrNMDhEl+srXfW0vyLFVh8r9GuY=";
  },
  stackableHooksSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "nim-stackable-hooks";
    rev = "75334780682e70b1adb58bf813d869e7f5df63f5";
    hash = "sha256-3RJlICnd6npijpbB0ZnMUmPkYeKQBGFBQoamkuEg8xI=";
  },
  ctTraceFormatSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "codetracer-trace-format-nim";
    rev = "31be9a10007c007af429951616c13bc275587c76";
    hash = "sha256-xEqzwMISwpA/JwzhSKK+TRU67Dj/F7Z8rSwOoYj/Cv4=";
  },
  # THIS DEFAULT HAD DRIFTED 46 COMMITS BEHIND `flake.lock`, and the drift is
  # exactly what the "Every entry mirrors a `flake.lock` pin" note above is
  # about. It stood at 65b190ba while the lock moved twice, so a consumer who
  # takes this file WITH its defaults — the nixpkgs path described in
  # nix/README.md, which has no flake plumbing to override them — built a
  # reprobuild host against an io-mon from before that project renamed the
  # tokens it uses to describe what a capture observed. Host and monitor shim
  # both come from this input, so they at least agreed with each other; what
  # they disagreed with was every capture file and every other build.
  #
  # `nixpkgs-package-src-sync` now checks this correspondence against the
  # `src` commit's lock (see the Sources header above).
  ioMonSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "io-mon";
    rev = "e05beda08343b04b3d53f008ebcd0fe7bd27d8b1";
    hash = "sha256-GmuldVzusLd3VQB8IFNz1tptxb555r1At2+CCaKDFL8=";
  },
  shmGsetSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "nim-shm-gset";
    rev = "6333cc915689559b00f81371734783c2e894ca45";
    hash = "sha256-DHLmzNF3ECzivASL9sfAddPRp1P8CkBhbouD9Y6kXWk=";
  },
  # nim-shm-queue: the `src` commit's build still requires it (its
  # `scripts/build_apps.sh` refuses to start without `SHM_QUEUE_SRC`), so the
  # snapshot keeps it. Nothing in the trees after that commit imports it, and
  # reprobuild's own flake passes `null`, which leaves it out of the build and
  # the wrapper. Drop the argument, its `nix/package-source-inputs.json` entry
  # and the two `shmQueueSrc != null` uses below when `src` moves past the
  # commit that removed the `nim-shm-queue-src` input.
  shmQueueSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "nim-shm-queue";
    rev = "84fd76b174d4868e703ba3d599668ee340e0b6ea";
    hash = "sha256-ph1AMDJSXCDuvC4JH6NxSU7yXEFYz4UjJ1zW+Tj19EA=";
  },
  # Added after the `src` commit, so it mirrors this tree's `flake.lock`
  # (see the Sources header).
  cliSpecSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "nim-cli-spec";
    rev = "f84589d39e613ad168cd466cf2638ff01b9da733";
    hash = "sha256-L6rUKEpYGfWDrmyLgUNrxMrVJd6LLo91mxe/w9W1IbA=";
  },
  # Added after the `src` commit too: nim-entrypoints, the `entrypoints`
  # package (the declarative description of a program's entry points); the
  # `compat/` shims in that repository are not part of the pin.
  entrypointsSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "nim-entrypoints";
    rev = "c661eba44f34146ae7c878c904a4c611191c355d";
    hash = "sha256-wVQ8GYhnE02m8HthlOQpfwfFr7S5w+p2HM4DrEpVuos=";
  },
  # Added after the `src` commit too: nim-exec-protocols, the
  # `exec_protocols` package (the Executable Protocol Note's library), which
  # nim-entrypoints, nim-cli-spec, runPerTest's producer and the
  # completion-files producer import.
  execProtocolsSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "nim-exec-protocols";
    rev = "ad6901b8f6d17e4d394d009b18bde41c4a7faa3c";
    hash = "sha256-Qi595p7wAOTl7avINEaZlHJe0A5IuN6LMf9rLWaX8Fs=";
  },
  # Added after the `src` commit too: confutils over a clispec description,
  # which repro's own command line is.
  confutilsSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "nim-confutils";
    rev = "7ac80e942f9d63fd58097c356ef5c64fa2987109";
    hash = "sha256-UAGtdMK/4kQwr9RsyVdQnkJFv+pY+cOc3epH69TD2cs=";
  },
  codetracerSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "codetracer";
    rev = "008950fa91fdd68a44f77f9c454eff5b7bf139fa";
    hash = "sha256-zoUpXtJicwLQjvG/CiGlFkC6BucIOsV7OKpOFflXTuA=";
  },
  ctTestRunnerSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "reprobuild-ct-test-runner";
    rev = "69167f4226e0faca4fb64cb0e913c7b49eddf853";
    hash = "sha256-n2acAPw0rBma3KsdKagKpoMKOa2baq5F7xMLVaofIFQ=";
  },
  testAdaptersSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "reprobuild-test-adapters";
    rev = "b0fc1bcb9c2f1cb6a7fc3a558592ae7051782c24";
    hash = "sha256-bDuj7DYj2nZtvG0em05EMy6/hK/RWIE917GHHZPq62Y=";
  },
  # The `test_certificates` package (test-certificates-tools): the store,
  # note-framing and note-merge rules of the test-certificate standard, which
  # the engine links instead of re-implementing. Source only, pure stdlib.
  testCertificatesToolsSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "test-certificates-tools";
    rev = "4b395de551d86c745d6eb8ebf7c7228df25298f5";
    hash = "sha256-kj7SWWfs675mrVpN5iiaBenh/hiKAP68aPNTADmSwP8=";
  },
  # Source only. reprobuild compiles `runquota_client`/`_codec`/`_core`/`_ipc`/
  # `_process`/`_protocol` out of this tree. The separate runquotaTools package
  # owns compilation of its binaries and their build-time dependencies.
  runquotaSrc ? fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "runquota";
    rev = "d828b6c238c4cd7faf531ed9fcb18b647b94ecdf";
    hash = "sha256-k4QPJCnkmTy3MuQxVlSGqT4paPVAjt18a5eTfWYTeTk=";
  },
}:
let
  # libblake3 has split `out`/`dev` outputs (dev has include/blake3.h, out has
  # lib/libblake3.so). config.nims's prefix-lookup expects a single tree
  # containing both, so join them with symlinkJoin. Older/newer nixpkgs ship a
  # single-output libblake3 that already has both; handle either shape.
  blake3Prefix = symlinkJoin {
    name = "libblake3-prefix";
    paths =
      if libblake3 ? dev then
        [
          libblake3.dev
          libblake3.out
        ]
      else
        [ libblake3 ];
  };

  # CodeTracer's top-level ct entry point imports the span-stream writer. Fail
  # during evaluation if a future pin regression silently points at a pre-span
  # trace-format tree; otherwise the first symptom is a slow, opaque native
  # compile failure.
  codeTracerTraceFormatNimSrc =
    let
      sourceRoot = "${ctTraceFormatSrc}/src";
      requiredModule = "${sourceRoot}/codetracer_trace_writer/span_stream.nim";
    in
    if builtins.pathExists requiredModule then
      sourceRoot
    else
      throw "ctTraceFormatSrc must contain ${requiredModule}";

  runtimeLibraries = [
    blake3Prefix
    xxhash
    sqlite.out
    openssl.out
    zstd.out
    clingo
  ];
  runtimeLibraryPath = lib.makeLibraryPath runtimeLibraries;
in
stdenv.mkDerivation (finalAttrs: {
  pname = "reprobuild";

  # A literal, as every nixpkgs package's version is: reading it out of
  # `${src}/reprobuild.nimble` would be import-from-derivation, which nixpkgs
  # forbids. reprobuild's flake overrides it with the value it parses from the
  # nimble manifest, and `checks.nixpkgs-package-version-sync` fails the build
  # if this literal and the manifest disagree, so the two cannot drift silently.
  version = "0.2.38";

  # The default source: a published commit whose `reprobuild.nimble` carries
  # `version` above and whose `flake.lock` pins the `*Src` defaults above
  # (`nixpkgs-package-src-sync` checks both, fetching this commit by its
  # hash). Move all three together (reprobuild's flake overrides it with its
  # own tree; the metacraft-labs/nixpkgs fork overrides it with the release
  # tag, see nix/README.md).
  src = fetchFromGitHub {
    owner = "metacraft-labs";
    repo = "reprobuild";
    rev = "a650b2034947eba87c809b1a7c9169f489aebd24";
    hash = "sha256-zHTZG97beP+AU5VSDYEroPZWBRackTvHMZHVCMnO0p4=";
  };

  strictDeps = true;
  dontConfigure = true;

  nativeBuildInputs = [
    just
    python3 # scripts/build_apps.sh stages the Nix daemon through Python.
    makeWrapper
    # installShellCompletion, for repro's completion scripts (postInstall).
    installShellFiles
    nimFork
    # Spec-Implementation M2a: clingo is the ASP solver reprobuild's
    # repro_solver lib binds against. The CLI tool is used by smoke tests and
    # the C library (libclingo.so + <clingo/clingo.h>) is what the Nim bindings
    # dlopen at runtime. Adding it to nativeBuildInputs makes the headers
    # visible during `just build`; the buildInputs entry below pulls the shared
    # library into the runtime closure.
    clingo
  ]
  ++ lib.optionals stdenv.hostPlatform.isDarwin [
    # Rewrites Mach-O install IDs and internal dependency paths before
    # postFixup adds the complete package LC_RPATH set. The signing hook is a
    # postFixupHooks entry: stdenv runs the derivation's postFixup body first,
    # so it signs only after our per-slice mutation and universal-image
    # reassembly.
    fixDarwinDylibNames
    darwin.autoSignDarwinBinariesHook
    coreutils
    file
  ];

  buildInputs = [
    libblake3
    sqlite
    xxhash
    clingo
    # repro-harvest-apt is compiled with --define:ssl (it walks
    # snapshot.debian.org's HTTPS InRelease signature chain), so Nim's std/net
    # openssl backend link step needs -lssl -lcrypto. macOS resolves these from
    # the system SDK, but the Linux nix sandbox has no system openssl — pull it
    # into the closure here.
    openssl
  ];

  env = {
    # The package runs no test, so it writes no test-helper dependency
    # lists (scripts/build_apps.sh's named mode; ReproOS Add-On Mode spec
    # §13 decision 65). Tests that would run its build/bin helpers refuse
    # them without a list, so nothing relies on one being here.
    REPRO_BUILD_APPS_HELPER_DEPS = "none";
    STACKABLE_HOOKS_BUILT_TOOLS_DIR = if stdenv.isDarwin then "${macosTools}" else "";
    BLAKE3_PREFIX = "${blake3Prefix}";
    NIMCRYPTO_SRC = "${nimcryptoSrc}";
    BEARSSL_SRC = "${bearsslSrc}";
    STACKABLE_HOOKS_SRC = "${stackableHooksSrc}/src";
    CODETRACER_TRACE_FORMAT_NIM_SRC = codeTracerTraceFormatNimSrc;
    IO_MON_SRC = "${ioMonSrc}/src";
    SHM_GSET_SRC = "${shmGsetSrc}/src";
    CLI_SPEC_SRC = "${cliSpecSrc}/src";
    ENTRYPOINTS_SRC = "${entrypointsSrc}/src";
    EXEC_PROTOCOLS_SRC = "${execProtocolsSrc}/src";
    CONFUTILS_SRC = "${confutilsSrc}";
    # Tier 3 of `config.nims`'s incremental-test-seam resolution, and the tier
    # this build has always needed. It runs in a pure sandbox with no
    # `../codetracer` in reach, so before this variable existed the packaged
    # build was the one build that compiled the standalone copy in
    # `reprobuild-ct-test-runner` instead of the file CodeTracer actually owns
    # — silently, and only because of where the sandbox happens to sit.
    #
    # NOT `CODETRACER_SRC`: that name belongs to the user override.
    CODETRACER_PINNED_SRC = "${codetracerSrc}/src";
    REPRO_CT_TEST_RUNNER_SRC = "${ctTestRunnerSrc}";
    REPRO_TEST_ADAPTERS_SRC = "${testAdaptersSrc}/src";
    TEST_CERTIFICATES_TOOLS_SRC = "${testCertificatesToolsSrc}/src";
    REPROBUILD_USE_SYSTEM_HASH_LIBS = "1";
    RUNQUOTA_SRC = "${runquotaSrc}";
    # config.nims's `-L`/rpath for the `-d:ssl` edges. Without it, a macOS
    # build (no sandbox) fell through to the `/nix/store/*-openssl-*` glob
    # and linked whichever OpenSSL sorted first -- one this derivation never
    # named, so the reference scan missed it and the cached package failed
    # on every other machine (`dyld: Library not loaded: …-openssl-3.4.3`).
    OPENSSL_LIBDIR = "${openssl.out}/lib";
    # The same holds for the two libraries `repro` dlopen()s by leaf name.
    # `scripts/build_apps.sh` turns these prefixes into link-time rpaths, and
    # unset it falls back to the first `/nix/store/*-clingo-*` and to
    # Homebrew's zstd: darwin builds are not sandboxed, so which one wins
    # depended on the builder (a second clingo outside the closure; two
    # OpenSSLs and Homebrew rpaths in one process). Both scripts now refuse
    # to build here without them, and `scripts/audit_macho_runtime.sh` rejects
    # any installed LC_RPATH outside the closure.
    ZSTD_PREFIX = "${zstd.out}";
    CLINGO_PREFIX = "${clingo}";
    SQLITE_PREFIX = "${sqlite.out}";
    XXHASH_PREFIX = "${xxhash}";
  }
  // lib.optionalAttrs (shmQueueSrc != null) {
    SHM_QUEUE_SRC = "${shmQueueSrc}/src";
  };

  buildPhase = ''
    runHook preBuild
    just build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin" "$out/lib" \
      "$out/share/reprobuild/nim-macro-sourcemaps/bin" \
      "$out/share/reprobuild/nim-macro-sourcemaps/lib"
    for bin in build/bin/*; do
      case "$bin" in
        *.json)
          # Nim emits macro source maps next to compiled binaries. Keep them as
          # package data, outside the public entry-point directory audited for
          # executable runtime roles.
          install -m644 "$bin" \
            "$out/share/reprobuild/nim-macro-sourcemaps/bin/$(basename "$bin")"
          ;;
        *)
          install -m755 "$bin" "$out/bin/$(basename "$bin")"
          ;;
      esac
    done
    for lib in build/lib/*; do
      [ -e "$lib" ] || continue
      case "$lib" in
        *.json)
          install -m644 "$lib" \
            "$out/share/reprobuild/nim-macro-sourcemaps/lib/$(basename "$lib")"
          ;;
        *)
          install -m755 "$lib" "$out/lib/$(basename "$lib")"
          ;;
      esac
    done

    # `reprobuild-nix-daemon` is the helper that `tool-provisioning=nix`
    # resolutions talk to. It used to be reachable only through
    # $REPROBUILD_SOURCE_ROOT/tools, i.e. an unpatched source checkout, so its
    # `#!/usr/bin/env python3` picked up whatever interpreter happened to be on
    # PATH. Under launchd's default environment that is macOS's system python3
    # (3.9), which cannot parse the script's PEP 604 `X | None` annotations —
    # the child died instantly and its stderr went to an unread pipe.
    #
    # Installing it here pins an absolute, known-good interpreter. libexec (not
    # bin) keeps it out of the wrapProgram loop below, which is for CLI entry
    # points. The interpreter is substituted explicitly rather than via
    # patchShebangs: bare patchShebangs resolves against HOST_PATH, whereas a
    # nativeBuildInputs python3 lands on the build PATH, so it silently left
    # `env python3` in place. --replace-fail also turns a future upstream
    # shebang change into a build error instead of silently restoring the
    # ambient-PATH behaviour.
    mkdir -p "$out/libexec"
    install -m755 tools/reprobuild-nix-daemon/reprobuild-nix-daemon \
      "$out/libexec/reprobuild-nix-daemon"
    substituteInPlace "$out/libexec/reprobuild-nix-daemon" \
      --replace-fail '#!/usr/bin/env python3' \
        '#!${python3}/bin/python3'
    runHook postInstall
  '';

  # Shell completion for Bash, Zsh and Fish, under $out/share where Nix-managed
  # shells find a profile's completions without setup: bash-completion and
  # fish through XDG_DATA_DIRS, zsh through `programs.zsh.enableCompletion`.
  # The scripts are printed by the binary just installed, so they always match
  # it; nixpkgs' documented pattern
  # (https://nixos.org/manual/nixpkgs/stable/#installshellfiles). This runs
  # before postFixup wraps the binaries, in the build sandbox (HOME is
  # /homeless-shelter, no daemon): `repro completion` only prints. The
  # scripts are written to files first so a failing or empty `completion`
  # fails the build here instead of installing an empty script. A cross build
  # cannot run the host binary and installs no completion.
  postInstall = lib.optionalString (stdenv.buildPlatform.canExecute stdenv.hostPlatform) ''
    for shell in bash zsh fish; do
      "$out/bin/repro" completion "$shell" > "$TMPDIR/repro-completion.$shell"
      grep -q __complete "$TMPDIR/repro-completion.$shell" || {
        echo "repro completion $shell printed no script that calls repro __complete" >&2
        exit 1
      }
    done
    # `--name repro` for Bash: `--cmd` alone would name it repro.bash, and the
    # unsuffixed name is the one every bash-completion 2.x loads and the one
    # `repro hooks ensure --shell-autocomplete` looks for in a Nix profile
    # before it adds a second, per-user registration.
    installShellCompletion --cmd repro \
      --bash --name repro "$TMPDIR/repro-completion.bash" \
      --zsh "$TMPDIR/repro-completion.zsh" \
      --fish "$TMPDIR/repro-completion.fish"
  '';

  # Installed entry points span ordinary linked libraries and bare leaf-name
  # dlopen()s (notably zstd and clingo). Normal fixup only retains paths visible
  # from link dependencies, so restore the full runtime family for every
  # installed ELF/Mach-O role. Linux uses a transitive DT_RPATH; Darwin needs
  # one LC_RPATH load command per directory and valid install IDs for every
  # installed dylib.
  #
  # The Linux monitor shim is the exception: it gets NO search path at all.
  # It is LD_PRELOADed into every monitored process, it needs only the C
  # runtime that process already has (DT_NEEDED libc.so.6 and the loader),
  # and it interposes dlopen(). glibc attributes a dlopen to the object
  # whose code calls the real dlopen, which is the shim, and searches that
  # object's DT_RPATH (dlopen(3) and ld.so(8):
  # https://man7.org/linux/man-pages/man3/dlopen.3.html,
  # https://man7.org/linux/man-pages/man8/ld.so.8.html). io-mon's
  # wrapper resolves a bare soname against the CALLER's search path first,
  # but on a miss it hands the soname to glibc unchanged, which then also
  # searches the shim's DT_RPATH. With the engine's runtime family there
  # (zstd, sqlite, openssl, blake3, xxhash, clingo), a monitored program
  # that cannot find libzstd.so.1 unmonitored found the engine's copy
  # under the monitor: the monitor changed which libraries the program
  # loads. Measured 2026-11-20 with reprobuild 0.2.24's packaged shim: a
  # probe built without libzstd in its RUNPATH loaded
  # `<zstd>/lib/libzstd.so.1` "RPATH from file librepro_monitor_shim.so"
  # under `repro test`, and failed to load it with the same shim stripped
  # of its DT_RPATH.
  postFixup = ''
    ${lib.optionalString stdenv.hostPlatform.isLinux ''
      for b in "$out"/bin/* "$out"/lib/*; do
        case "$(basename "$b")" in
          librepro_monitor_shim.so)
            ${patchelf}/bin/patchelf --remove-rpath "$b"
            continue
            ;;
        esac
        if orig=$(${patchelf}/bin/patchelf --print-rpath "$b" 2>/dev/null); then
          ${patchelf}/bin/patchelf --force-rpath \
            --set-rpath "$orig''${orig:+:}${runtimeLibraryPath}" "$b"
        fi
      done
      # Fail the build rather than publish a shim that changes library
      # resolution in the programs it monitors.
      shim="$out/lib/librepro_monitor_shim.so"
      if [ -e "$shim" ] && [ -n "$(${patchelf}/bin/patchelf --print-rpath "$shim")" ]; then
        echo "error: $shim carries a library search path; it must carry none" >&2
        exit 1
      fi
    ''}

    ${lib.optionalString stdenv.hostPlatform.isDarwin ''
      # fixDarwinDylibNames is a fixupOutputHook and has already run. Copy thin
      # images or extract universal slices, mutate each architecture
      # independently, then reassemble universal images.
      # autoSignDarwinBinariesHook is registered in postFixupHooks, which stdenv
      # invokes after this implicit postFixup body, so arm64/arm64e signatures
      # cover final bytes.
      FILE=${file}/bin/file \
      STAT=${coreutils}/bin/stat \
      CP=${coreutils}/bin/cp \
      MV=${coreutils}/bin/mv \
      ${bash}/bin/bash ${finalAttrs.src}/scripts/fixup_macho_runtime.sh "$out" \
        ${lib.concatStringsSep " " (map (library: "${library}/lib") runtimeLibraries)}
    ''}

    # Provider/interface compilation happens after installation, in the caller's
    # project. Keep the package's exact source inputs in its runtime closure and
    # expose them as defaults to every entry point. `--set-default` preserves
    # explicit development/source overrides while making an ordinary installed
    # package independent of sibling checkouts and the build-time dev shell.
    # REPROBUILD_RUNTIME_LIBRARY_PATH is compiler input, not a loader variable:
    # generated interface/provider binaries bake these dirs into their own
    # RPATH. In particular, do not inject LD_LIBRARY_PATH or DYLD_* into
    # wrappers because arbitrary user build actions inherit the wrapper
    # environment.
    #
    # THE NAME LIST IS A CONTRACT. The native packaging layer shares
    # `ReprobuildWrapperVariables`; `ReprobuildNixRuntimeToolVariables` adds the
    # two RunQuota executables supplied only by the Nix runtime closure.
    # `t_packaging_wrapper_vars_match_flake.nim` checks both, so common source
    # defaults cannot drift and native wrappers never name unbundled tools.
    #
    # THE CARGO SHIM IS NOT WRAPPED EITHER. `bin/repro-cargo-shim` is installed
    # as `libexec/repro-cargo-shim/cargo` (below), a directory a dev shell or a
    # session launcher puts first on PATH, so that every `cargo` there runs it.
    # A wrapper script in front would put a shell start-up and the package's
    # REPROBUILD_* variables into every cargo command and into every program
    # cargo then runs: the shim must change nothing the caller can observe.
    # THE GRAPH HELPER IMAGE IS NOT WRAPPED. `bin/reprobuild-helper` is never
    # typed by a user: the engine runs it (from beside its own image, see
    # `graphHelperImagePath` in `libs/repro_core/src/repro_core/cli_images.nim`)
    # as the argv of the build graph's own helper actions, in place of the
    # engine image it used to run there. The engine named its UNWRAPPED image
    # (`.reprobuild-wrapped`, its `getAppFilename()`) for those actions, so the
    # helper runs unwrapped too: same environment as before, no wrapper shell
    # in the action's process tree. Asserted below.
    for b in "$out"/bin/*; do
      test -x "$b" || continue
      [ "$(basename "$b")" = reprobuild-helper ] && continue
      [ "$(basename "$b")" = repro-cargo-shim ] && continue
      wrapProgram "$b" \
        --set-default REPROBUILD_RUNTIME_LIBRARY_PATH ${runtimeLibraryPath} \
        --set-default REPROBUILD_SOURCE_ROOT ${finalAttrs.src} \
        --set-default BLAKE3_PREFIX ${blake3Prefix} \
        --set-default NIMCRYPTO_SRC ${nimcryptoSrc} \
        --set-default BEARSSL_SRC ${bearsslSrc} \
        --set-default STACKABLE_HOOKS_SRC ${stackableHooksSrc}/src \
        --set-default REPRO_ENGINE_CODETRACER_TRACE_FORMAT_NIM_SRC ${codeTracerTraceFormatNimSrc} \
        --set-default REPRO_ENGINE_IO_MON_SRC ${ioMonSrc}/src \
        --set-default REPRO_ENGINE_SHM_GSET_SRC ${shmGsetSrc}/src \
        ${lib.optionalString (shmQueueSrc != null) "--set-default REPRO_ENGINE_SHM_QUEUE_SRC ${shmQueueSrc}/src"} \
        --set-default CLI_SPEC_SRC ${cliSpecSrc}/src \
        --set-default ENTRYPOINTS_SRC ${entrypointsSrc}/src \
        --set-default EXEC_PROTOCOLS_SRC ${execProtocolsSrc}/src \
        --set-default CONFUTILS_SRC ${confutilsSrc} \
        --set-default CODETRACER_PINNED_SRC ${codetracerSrc}/src \
        --set-default REPRO_CT_TEST_RUNNER_SRC ${ctTestRunnerSrc} \
        --set-default REPRO_TEST_ADAPTERS_SRC ${testAdaptersSrc}/src \
        --set-default REPRO_ENGINE_TEST_CERTIFICATES_TOOLS_SRC ${testCertificatesToolsSrc}/src \
        --set-default REPROBUILD_USE_SYSTEM_HASH_LIBS 1 \
        --set-default REPROBUILD_NIX_DAEMON_BIN "$out/libexec/reprobuild-nix-daemon" \
        --set-default RUNQUOTA_SRC ${runquotaSrc} \
        --set-default RUNQUOTAD_BIN ${runquotaTools}/bin/runquotad \
        --set-default RUNQUOTA_BIN ${runquotaTools}/bin/runquota \
        --set-default SQLITE_PREFIX ${sqlite.out} \
        --set-default XXHASH_PREFIX ${xxhash} \
        --set-default CLINGO_PREFIX ${clingo} \
        --set-default REPRO_NIM_COMPILER ${nimFork}/bin/nim
      # Tag only defaults actually added by this wrapper. Foreign capture must
      # compare against caller state, not mistake compiler inputs for that state.
      ${python3}/bin/python3 scripts/mark_wrapper_defaults.py "$b"
    done

    # Dependency-Attribution MAC-1 — make the thin client and the engine agree
    # on ONE spelling of the engine image.
    #
    # `$out/bin/repro` is the THIN DAEMON CLIENT and `$out/bin/reprobuild` is
    # the full CLI (see `libs/repro_core/src/repro_core/cli_images.nim`). Both
    # went through the `wrapProgram` loop above, so `$out/bin/reprobuild` is
    # now a wrapper SCRIPT and the real 22 MB image is at
    # `$out/bin/.reprobuild-wrapped`.
    #
    # WHAT GOES WRONG IF THEY DISAGREE, and it is not cosmetic. The path each
    # client hands `startUserDaemon` is the path whose DIGEST is compared
    # against the running daemon's (`expectedDaemonRunningDigestHex`). The
    # engine passes its own `getAppFilename()`, i.e. `.reprobuild-wrapped`.
    # A thin client that passed the wrapper script would compute a different
    # digest, conclude the daemon is stale, and shut it down -- and the next
    # invocation of the engine would conclude the same in reverse. Alternating
    # the two would restart the daemon every time, destroying precisely the
    # warm daemon the thin client exists to exploit. The same path also
    # decides where the Tier-2a/2b providers are looked for
    # (`parentDir(publicCliPath)`), which fails SILENTLY.
    #
    # `resolveFullCli` therefore probes `.reprobuild-wrapped` FIRST, which
    # both names the same bytes the engine names and keeps `parentDir` at
    # `$out/bin` where the provider binaries are. `.<name>-wrapped` is
    # makeWrapper's own convention (nixpkgs `setup-hooks/make-wrapper.sh`:
    # `hidden="$(dirname "$prog")/.$(basename "$prog")"-wrapped`) and is
    # ASSERTED rather than assumed: if nixpkgs ever changes it, this fails the
    # build here instead of shipping a package whose daemon restarts on every
    # other invocation.
    #
    # The thin client is asserted too. It is wrapped like everything else in
    # `$out/bin`, and that is load-bearing in the other direction: the engine
    # it `execv`s is the UNWRAPPED image, which inherits its runtime variables
    # from this process -- so if the thin client ever stopped being wrapped,
    # every `--set-default` in `ReprobuildWrapperVariables` would be missing
    # for every handed-over invocation, i.e. for every interactive build.
    for hidden in .reprobuild-wrapped .repro-wrapped; do
      test -e "$out/bin/$hidden" || {
        echo "expected makeWrapper to leave an unwrapped image at" \
             "$out/bin/$hidden; the hidden-name convention changed, or" \
             "$out/bin/''${hidden#.} stopped being wrapped." >&2
        exit 1
      }
    done
    # The M5 self-host layout's bootstrap location, kept working: a launcher at
    # `bin/repro` resolves its bootstrap at `<bin>/../libexec/reprobuild/`, and
    # a bootstrap there is a PAIR -- the thin client plus the engine beside it,
    # which is how the thin client's sibling probe finds its engine.
    mkdir -p "$out/libexec/reprobuild"
    ln -sfn "$out/bin/.repro-wrapped" "$out/libexec/reprobuild/repro"
    ln -sfn "$out/bin/.reprobuild-wrapped" \
      "$out/libexec/reprobuild/reprobuild"
    # The engine's graph helper image ships beside the engine wherever the
    # engine is, and unwrapped (see the wrapProgram loop): the engine refuses
    # to run the build graph's helper commands itself when it is missing.
    test -x "$out/bin/reprobuild-helper" && \
      ! test -e "$out/bin/.reprobuild-helper-wrapped" || {
        echo "expected an unwrapped $out/bin/reprobuild-helper beside the" \
             "engine; it is missing or was wrapped" >&2
        exit 1
      }
    ln -sfn "$out/bin/reprobuild-helper" \
      "$out/libexec/reprobuild/reprobuild-helper"
    # The cargo shim: a file named `cargo` in a directory of its own, so that
    # prepending the directory (and nothing else) puts the shim ahead of the
    # real cargo. A symlink, resolved by the shim by file identity when it
    # looks for the next cargo on PATH.
    test -x "$out/bin/repro-cargo-shim" && \
      ! test -e "$out/bin/.repro-cargo-shim-wrapped" || {
        echo "expected an unwrapped $out/bin/repro-cargo-shim; it is" \
             "missing or was wrapped" >&2
        exit 1
      }
    mkdir -p "$out/libexec/repro-cargo-shim"
    ln -sfn "$out/bin/repro-cargo-shim" \
      "$out/libexec/repro-cargo-shim/cargo"
  '';

  # Exposed so a consumer that has to compile against the SAME prefixes this
  # package was fixed up against (reprobuild's dev shell, its pre-commit hooks,
  # and its packaged-runtime-compile check) can read them back instead of
  # re-deriving them. A second `symlinkJoin` or a second `runtimeLibraries` list
  # spelled out elsewhere is exactly how the two would come to differ.
  passthru = {
    inherit
      blake3Prefix
      codeTracerTraceFormatNimSrc
      runtimeLibraries
      runtimeLibraryPath
      nimFork
      ;
    # The source arguments as given, read back by the flake check
    # `nixpkgs-package-src-sync` to compare the defaults with `flake.lock`.
    sources = {
      inherit
        nimcryptoSrc
        bearsslSrc
        stackableHooksSrc
        ctTraceFormatSrc
        ioMonSrc
        shmGsetSrc
        shmQueueSrc
        cliSpecSrc
        entrypointsSrc
        execProtocolsSrc
        confutilsSrc
        codetracerSrc
        ctTestRunnerSrc
        testAdaptersSrc
        testCertificatesToolsSrc
        runquotaSrc
        ;
    };
  };

  meta = {
    description = "Reprobuild build system";
    homepage = "https://github.com/metacraft-labs/reprobuild";
    license = lib.licenses.asl20;
    mainProgram = "repro";
    maintainers = [ ];
    # nixpkgs 26.11 dropped x86_64-darwin (see flake.nix `systems`).
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
      "aarch64-darwin"
    ];
  };
})
