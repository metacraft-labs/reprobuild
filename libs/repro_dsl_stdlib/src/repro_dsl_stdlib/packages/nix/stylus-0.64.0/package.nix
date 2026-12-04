# The stylus CLI, from npm, pinned by ``package-lock.json`` (and
# ``npmDepsHash`` for the fetched dependency tree).
#
# The package as a function of ``pkgs``: ``flake.nix`` passes the locked
# nixpkgs input, ``default.nix`` the sibling ``../nixpkgs.nix``.
#
# The source is exactly ``package.json`` and ``package-lock.json``, under a
# fixed name. It used to be the whole directory (``./.``), which now also
# holds the Nix files, so an edit to a comment in ``flake.nix`` would have
# rebuilt stylus, and the flake and non-flake evaluations would have
# differed in the source's store name.
{ pkgs }:
pkgs.buildNpmPackage {
  pname = "reprobuild-stylus-provisioning";
  version = "1.0.0";
  src = builtins.path {
    name = "reprobuild-stylus-provisioning-src";
    path = ./.;
    filter = path: type:
      builtins.elem (baseNameOf path) [ "package.json" "package-lock.json" ];
  };
  npmDepsHash = "sha256-KdTsfQPnTJMAjqEHqF2ZIarebu3OoeYf1e8qBmWrraw=";
  dontNpmBuild = true;
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/node_modules/reprobuild-stylus-provisioning $out/bin
    cp -R node_modules package.json package-lock.json \
      $out/lib/node_modules/reprobuild-stylus-provisioning/
    ln -s \
      $out/lib/node_modules/reprobuild-stylus-provisioning/node_modules/.bin/stylus \
      $out/bin/stylus
    runHook postInstall
  '';
}
