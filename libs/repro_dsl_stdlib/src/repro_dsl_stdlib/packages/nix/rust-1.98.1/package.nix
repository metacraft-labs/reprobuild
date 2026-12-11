# The Rust 1.98.1 toolchain, realized through the NIX provisioning channel
# from rust-lang's own release archive by ``./release.nix``, which says why
# it is not ``nixpkgs#rustc`` and how the archive is adapted.
#
# The digests are upstream's ``rust-1.98.1-<triple>.tar.xz.sha256``
# (read 2026-12-11; equal to channel-rust-1.98.toml's ``xz_hash`` rows),
# and equal those of the ``tarball`` arms in ``packages/rustc.nim`` and
# ``packages/cargo.nim``; ``rust_toolchain_pins`` holds the same rows.
#
# The package as a function of ``pkgs``: ``flake.nix`` passes the locked
# nixpkgs input for each system, ``default.nix`` the sibling
# ``../nixpkgs.nix`` or a ``pkgs`` a check names to evaluate it for another
# platform, for example the same pin with ``crossSystem`` aarch64 (decision
# 35: a realisation and build on aarch64-linux).
{ pkgs }:
import ./release.nix {
  inherit pkgs;
  version = "1.98.1";
  archives = {
    x86_64-linux = {
      triple = "x86_64-unknown-linux-gnu";
      sha256 = "5326b36c53de11d148c8f8dab6553a3d1006c2cfd32123683073fad3c302605b";
    };
    aarch64-linux = {
      triple = "aarch64-unknown-linux-gnu";
      sha256 = "0b514a8cc1cbcd939bff0f151661fe58b6ea5c7a7f645a5098c69e32e8c1e0a2";
    };
    aarch64-darwin = {
      triple = "aarch64-apple-darwin";
      sha256 = "8f7c9de34c12c66dc55a6dbdd63b2b9645d4418775d4b975b0078a602f66e3e8";
    };
    x86_64-darwin = {
      triple = "x86_64-apple-darwin";
      sha256 = "0d5aea6011d3b553e5aa71580b0cd7f9f0614eef17f7e5767e6bc161541ed85f";
    };
  };
}
