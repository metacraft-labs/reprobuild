# An older git, for the tests that must hold with every git a CI runner may
# have. The dev shell exports its binary as `REPRO_TEST_OLDER_GIT`.
#
# Why 2.39.5: it is the git of the self-hosted CI runners on which every
# lock-pinned producer checkout failed, because that git reads
# `--end-of-options` after `checkout --detach` as a pathspec and refuses it
# (tests/integration/t_lock_pinned_fetch_reads_no_lock_value_as_an_option.nim).
# nixpkgs carries only its current git, so this one is built from the upstream
# release tarball.
#
# Only what the tests need: the `git` driver and its local transport
# (`git-upload-pack` for fetches from a path). No HTTP, no Perl, Python or Tcl
# tools, no translations, no documentation. SHA-1 is git's own block
# implementation (`NO_OPENSSL`), so no TLS library is linked in.
#
# Release tarball: https://www.kernel.org/pub/software/scm/git/
# Build knobs: the comment block at the top of git's Makefile.
{
  lib,
  stdenv,
  fetchurl,
  zlib,
}:

stdenv.mkDerivation rec {
  pname = "git-older-for-tests";
  version = "2.39.5";

  src = fetchurl {
    url = "https://www.kernel.org/pub/software/scm/git/git-${version}.tar.xz";
    sha256 = "0nbb0qwjqhy2v22a4rp25v18czirlybnh9ikra3akx4d6wnak3f5";
  };

  buildInputs = [ zlib ];

  # git's Makefile is configured by variables, not by ./configure.
  dontConfigure = true;
  makeFlags = [
    "prefix=${placeholder "out"}"
    "NO_TCLTK=1"
    "NO_GETTEXT=1"
    "NO_PERL=1"
    "NO_PYTHON=1"
    "NO_CURL=1"
    "NO_EXPAT=1"
    "NO_OPENSSL=1"
    "NO_INSTALL_HARDLINKS=1"
    "INSTALL_SYMLINKS=1"
  ];
  # This release predates C23, which current gcc defaults to: C23's
  # <stddef.h> defines an `unreachable()` macro that collides with a function
  # in git 2.39's reflog.c. Build it as the C it was written in.
  env.NIX_CFLAGS_COMPILE = "-std=gnu17";
  enableParallelBuilding = true;
  installTargets = [ "install" ];
  # The test suite of a release we only use as a fixture is not ours to run.
  doCheck = false;

  meta = {
    description = "git ${version}, an older git for reprobuild's tests";
    homepage = "https://git-scm.com/";
    license = lib.licenses.gpl2Only;
    # Built and used on Linux only (see `REPRO_TEST_OLDER_GIT` in flake.nix).
    platforms = lib.platforms.linux;
    mainProgram = "git";
  };
}
