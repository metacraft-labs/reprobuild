# The package for a non-flake evaluation (``nix-build default.nix``), with
# the sibling ``../nixpkgs.nix`` pin. ``flake.nix`` beside it builds the same
# derivation from the locked nixpkgs input, in pure mode; see
# ``package.nix`` for what the package is. ``pkgs`` is a parameter so that a
# check can evaluate the package for another platform.
{ pkgs ? import ../nixpkgs.nix }:
import ./package.nix { inherit pkgs; }
