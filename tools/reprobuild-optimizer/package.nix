# reprobuild-optimizer: the optional exact-solver package of the layout
# search (spec/Build-Layout-Analysis-And-Search.md, "The optimizer package
# (D3)"). A separate executable; the engine never links it. `repro graph
# --view=partition-candidates` runs it when it is on PATH (or named by
# $REPROBUILD_OPTIMIZER) and falls back to its built-in heuristic otherwise.
#
#   nix build .#reprobuild-optimizer
#   nix profile install .#reprobuild-optimizer
{ runCommand, python3 }:
let
  python = python3.withPackages (ps: [ ps.ortools ]);
in
runCommand "reprobuild-optimizer-0.1.0"
  {
    meta = {
      description = "Exact solvers (OR-Tools CP-SAT) for reprobuild's layout search";
      mainProgram = "reprobuild-optimizer";
    };
  }
  ''
    mkdir -p $out/bin
    # -I: isolated mode, so nothing beside the caller's working directory is
    # imported in place of a module of the solver.
    sed '1s|.*|#!${python}/bin/python3 -I|' ${./reprobuild_optimizer.py} \
      > $out/bin/reprobuild-optimizer
    chmod +x $out/bin/reprobuild-optimizer
    $out/bin/reprobuild-optimizer --version
  ''
