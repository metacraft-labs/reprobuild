# The package as a pure locked flake (``package.nix`` holds what it is).
#
# nixpkgs is a locked input at the stdlib's canonical revision
# (``nixpkgs_pin.CanonicalNixpkgsRev``; the same revision ``../nixpkgs.nix``
# pins), imported with an explicit empty ``config`` and ``overlays`` so that
# ``NIXPKGS_CONFIG``, ``~/.config/nixpkgs`` and overlays in the environment
# cannot reach the evaluation. The four stdlib flakes lock the same input.
{
  description = "reprobuild stdlib: the AppImage type-2 runtime 20251108 (the upstream release asset)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/addf7cf5f383a3101ecfba091b98d0a1263dc9b8";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system:
        f (import nixpkgs { inherit system; config = { }; overlays = [ ]; }));
    in {
      packages = forAllSystems (pkgs: {
        default = import ./package.nix { inherit pkgs; };
      });
    };
}
