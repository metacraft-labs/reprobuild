# Nim 2.2.10, built and wrapped by the stdlib's CANONICAL nixpkgs.
#
# ## Why not ``nixpkgs#nim`` at a snapshot that carries 2.2.10
#
# Recipe compilation requires Nim 2.2.10 (operator decision of 2026-11-24),
# and the canonical snapshot carries 2.2.4. The catalog used to take
# ``nixpkgs#nim`` from the snapshot the engine's bootstrap uses for its own
# Nim (eec3e392...), which carries 2.2.10. But nixpkgs' Nim wrapper is not
# only the compiler: it fixes the C compiler Nim runs as its backend
# (``makeWrapper --set-default CC <stdenv.cc>/bin/gcc``, and ``nim.cfg``
# reads ``$CC`` for ``gcc.exe`` / ``gcc.linkerexe``). That snapshot's
# ``stdenv.cc`` is gcc 15 over glibc 2.42, while every other catalog tool,
# the catalog's own ``gcc`` among them, is built over the canonical
# snapshot's glibc 2.40. So a ``nim c --app:lib`` in an action that also
# runs the catalog's ``coreutils`` built a library that needs glibc 2.42's
# ``libm``, and preloading it into the action's ``true`` failed with
# ``version `GLIBC_ABI_DT_X86_64_PLT' not found`` (seen in io-mon's
# preload tests under ``repro test`` on Linux).
#
# ## What this is
#
# The canonical snapshot's own Nim 2.2 recipe (``nim-unwrapped-2_2`` and
# its wrapper ``nim-2_2``), given the 2.2.10 release archive and the four
# patches the eec3e392 snapshot applies to that release (copied beside this
# file; ``extra-mangling.patch`` is that snapshot's rebase of the canonical
# ``extra-mangling-2.patch`` onto 2.2.10). Everything else comes from the
# canonical snapshot: the C compiler the wrapper defaults ``CC`` / ``CXX``
# to is the canonical ``stdenv.cc`` (the derivation the catalog's ``gcc``
# realizes), and the libraries the wrapper puts on ``LD_LIBRARY_PATH``
# (openssl, pcre) are the canonical ones. One glibc for the whole action.
#
# The bootstrap compiler is built with the release's ``build.sh``, as the
# eec3e392 recipe does for 2.2.10 (the canonical recipe's plain ``make``
# targets the 2.2.4 csources layout).
#
# The package as a function of ``pkgs``: ``flake.nix`` passes the locked
# nixpkgs input, ``default.nix`` the sibling ``../nixpkgs.nix``.
{ pkgs }:
let
  version = "2.2.10";
  src = pkgs.fetchurl {
    url = "https://nim-lang.org/download/nim-${version}.tar.xz";
    # The digest the eec3e392 snapshot's ``nim-unwrapped`` pins.
    hash = "sha256-eVe37QBCBrzxC8xPO0dEFTh45i8kMVUqmo6dP0Do1dU=";
  };
  bootstrapCompiler = pkgs.stdenv.mkDerivation {
    pname = "nim-bootstrap";
    inherit version src;
    enableParallelBuilding = true;
    buildPhase = ''
      runHook preBuild
      ./build.sh
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dt $out/bin bin/nim
      runHook postInstall
    '';
  };
  unwrapped = pkgs.nim-unwrapped-2_2.overrideAttrs (old: {
    inherit version src;
    patches = [
      ./NIM_CONFIG_DIR.patch
      ./nixbuild.patch
      ./extra-mangling.patch
      ./openssl.patch
    ];
    # The eec3e392 recipe's flags for 2.2.10. The canonical recipe adds
    # ``-d:nativeStacktrace``, which no longer compiles there
    # (``lib/system/excpt.nim``: ``add(string, cstring)``), and
    # ``-d:useGnuReadline``.
    kochArgs = [
      "--cpu:${old.passthru.nimHost.cpu}"
      "--os:${old.passthru.nimHost.os}"
      "-d:release"
    ];
    configurePhase = ''
      runHook preConfigure
      cp ${bootstrapCompiler}/bin/nim bin/
      echo 'define:nixbuild' >> config/nim.cfg
      runHook postConfigure
    '';
  });
in
pkgs.nim-2_2.override { nim-unwrapped-2_2 = unwrapped; }
