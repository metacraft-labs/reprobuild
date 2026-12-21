# The engine a Reprobuild checkout's managed git hooks must be anchored to:
# the org pin's package, spelled as the path a hook records for it
# (`<out>/bin/reprobuild`, the makeWrapper script `hooks ensure` bakes).
#
# `pins` is the parsed pin set of metacraft-labs/metacraft-github-actions
# (its flake output `pins`). Only the pinned flake's evaluation is needed for
# the out path, never its build: the string context is dropped, so the dev
# shell does not depend on (or build) the pinned engine. The dev shell's
# hook check (scripts/assert-managed-hooks.sh, SEC-1015) compares the
# recorded anchor with this path; nothing resolves an engine from PATH.
pins: system:
let
  pin = pins.reprobuild;
  pkg = (builtins.getFlake pin.flakeRef).packages.${system}.${pin.attrs.repro};
in
"${builtins.unsafeDiscardStringContext pkg.outPath}/bin/reprobuild"
