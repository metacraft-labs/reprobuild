## Prints the managed-hook contract tokens of the reprobuild tree it is
## compiled in, one per line, in the order of the managed hooks.
##
## It is not built from where it sits. ``managed_hook_release_records.sh``
## copies it to the ROOT of the tree being measured (the working tree for a
## new release, a worktree of the tag when a record is rebuilt), so the
## tree's own ``config.nims`` resolves ``repro_cli_support`` and every
## library under it at that tree's revision. The token it prints is therefore
## the one that revision's ``repro hooks ensure`` writes into a managed body,
## and the one a later build recognizes when it migrates that body.
##
## It has to compile against every release it may be asked about, back to
## ``v0.2.0``. ``managedHookContract`` is exported by all of them;
## ``managedHookContractsOfThisBuild`` (which also says which hooks the build
## manages) only from ``v0.2.10``. Before that the five hooks below are the
## set every such release manages: checked against each tag's
## ``VcsHookNames`` when the records were seeded.

import std/[algorithm, tables]
import repro_cli_support

const LegacyManagedHooks = ["pre-commit", "pre-push", "post-commit",
                            "post-merge", "post-checkout"]

when compiles(managedHookContractsOfThisBuild()):
  let contracts = managedHookContractsOfThisBuild()
  var hooks: seq[string]
  for hookName in contracts.keys:
    hooks.add(hookName)
  # Table order is not stable across Nim versions; the record is compared
  # line by line, so the order is fixed here: the legacy order first, then
  # any hook a later release adds, by name.
  hooks.sort(proc (a, b: string): int =
    let ia = LegacyManagedHooks.find(a)
    let ib = LegacyManagedHooks.find(b)
    if ia >= 0 and ib >= 0: cmp(ia, ib)
    elif ia >= 0: -1
    elif ib >= 0: 1
    else: cmp(a, b))
  for hookName in hooks:
    echo contracts[hookName]
else:
  for hookName in LegacyManagedHooks:
    echo managedHookContract(hookName)
