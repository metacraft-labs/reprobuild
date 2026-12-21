# The engine a Reprobuild checkout's managed git hooks must be anchored to:
# the org pin's package, spelled as the path a hook records for it
# (`<out>/bin/reprobuild`, the makeWrapper script `hooks ensure` bakes), and
# the installable that builds it, for a host that does not have it yet.
#
# `pins` is the parsed pin set of metacraft-labs/metacraft-github-actions
# (its flake output `pins`). Only the pinned flake's evaluation is needed for
# the out path, never its build: the string context is dropped, so the dev
# shell does not depend on (or build) the pinned engine. The dev shell's
# hook check (scripts/assert-managed-hooks.sh, SEC-1015) and its cargo shim
# (scripts/anchored-engine-prefix.sh) compare the recorded anchor with
# `anchor`; when that path is absent from the store, their repair advice
# realises it first with `nix build --no-link '<installable>'`. Nothing
# resolves an engine from PATH.
pins: system:
let
  pin = pins.reprobuild;
  attr = pin.attrs.repro;
  pkg = (builtins.getFlake pin.flakeRef).packages.${system}.${attr};
in
{
  anchor = "${builtins.unsafeDiscardStringContext pkg.outPath}/bin/reprobuild";
  installable = "${pin.flakeRef}#packages.${system}.${attr}";
}
