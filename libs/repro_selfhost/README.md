# repro_selfhost

Pin resolution for reprobuild's own versions. Turns a project's committed
`repro.lock` entry for the `reprobuild` package into the store prefix holding
that version's image, so the resolving launcher
([`apps/repro-trampoline`](../../apps/repro-trampoline)) can exec it.

There is no version file. The only inputs are the committed lock and the
store's own naming contract; see
[`docs/user-guide/pinning-reprobuild-itself.md`](../../docs/user-guide/pinning-reprobuild-itself.md)
for the user-facing shape.

## Why it is its own library

The launcher is the first thing that runs and the last thing that may assume
anything. If resolving "which reprobuild does this project pin" needed the
store runtime, the launcher would open SQLite in order to find the binary that
owns the store — a dependency loop solved by a flag rather than by
construction.

So this library links **`repro_lock`** plus the store's two pure halves —
`repro_local_store/prefix_paths` (the directory arithmetic) and
`repro_local_store/realization_hash` (the hash that arithmetic is keyed on) —
and nothing else. Resolution is arithmetic over a document. The half that
needs a database transaction lives in `repro_selfhost/install`, which the CLI
imports and the launcher does not.

## The pin is an ordinary locked dependency

Nothing here defines a lock format, and nothing here parses one. The pin is
read with `repro_lock.parseLockedDependencies`, and it is the same
`LockedDep` shape a store-realized `nim` or `gcc` would get:

```toml
deps = [{ name = "reprobuild", path = "", coord_kind = "store",
          store_hash = "cba8eeac…", integrity = "blake3:cba8eeac…",
          version = "0.1.4", … }]
```

A recipe produces it by declaring `packageSource "reprobuild", "store"` beside
its `uses:` entry; `repro lock refresh` solves the package, and MO-11's
pre-existing `repro_lock.lockedDepsFromPackages` lifts the solved package into
the coordinate above. This library is the first consumer of that lift, not a
private path beside it.

## Submodules

| Module | Purpose |
|---|---|
| `repro_selfhost` | `SelfPin` / `SelfPinState`, `selfPinFrom`, the prefix arithmetic (`selfPrefixAbsolutePath`, `selfExecutableIn`), `pinRootIdFor`. Store-runtime-free. |
| `repro_selfhost/handover` | `decideHandOver` / `handOverEnvironment`: what the ENGINE does when started as the bootstrap in a project that pins a different reprobuild (M5 extension, rule 3). Pure; the side effects live in `repro_cli_support/project_pins`. |
| `repro_selfhost/install` | `installSelfImage` (via the store's generic `realizePrefix`), `attachPinRoot`, `dropPinRoot`, `prunePinRoots`, `listSelfPrefixes`. Needs `repro_local_store`. |

The umbrella module `repro_selfhost` is re-exported by the install half, so a
caller that needs both imports one module.

## The provider compiler is the second pinnable package

`PinnedPackage` names what a pin resolves: `reprobuildPin()` and
`providerNimPin()` (the `nim` that compiles the project's provider, M5
extension rule 1). Both go through the same `pinFromParsed`, the same tamper
check, the same prefix arithmetic (`prefixIdFor(pkg, …)`) and the same pin
roots (`pin:<package>:<project>`). The reprobuild prefix id is byte-for-byte
what it was before the generalization, which a test pins. `projectPinsFor`
reads both pins from one parse of the lock.

## A coordinate is checked against its own content

`ckStore` is content-addressed: `store_hash` is a BLAKE3 over the entry's
canonical solved identity (name + version + platform), and `integrity` is that
same value tagged with its algorithm. So the lock states its own checksum, and
a reader that takes it on trust is not reading a content-addressed coordinate
at all.

`pinFromLockText` recomputes the address from the **lock's own** fields and
returns `spsTampered` when either the address or the integrity disagrees. That
state is deliberately distinct from `spsNotAddressable`:

| State | Meaning | What the launcher does |
|---|---|---|
| `spsPinned` | a coordinate that matches its content | exec that prefix |
| `spsTampered` | a pin governs here and its coordinate is not its content | refuse, exit 70, **never** fall back |
| `spsNotAddressable` | a `reprobuild` entry with no usable coordinate (a bare definition identity, as this repository's own lock still has) | delegate to the bootstrap |
| `spsNoPin` / `spsNoProject` | nothing pins here | delegate to the bootstrap |

The refusal matters more than it looks: without it the only obstacle to a
hand-edited version was that the invented address happened to be absent from
the store, and the diagnosis a user then got — "that version is not
installed" — sent them to install the version their edit had invented.

## Which project an unasked command belongs to

Shell hooks and prompts run `shell hook`, `dev-env export`,
`dev-env deactivate`, `prompt` and `completion`. The engine started first
decides which allowed project such a command belongs to, and a hand-over keeps
that decision. `dev-env export` is handed over with the project as its working
directory. The others read no recipe. The running engine answers them itself,
unless the pinned release is known to decide the project in the same way
(`releaseDecidesByProject`). It knows that from the version number, which is all
a lock says about a release.

## Pin roots are derived, not declared

`repro_local_store` already had `rkPin` in `RootKind` and nothing used it. A
pin root differs from every other kind in one way: it is not an assertion
somebody made, it is a consequence of what a project's committed lock says
right now, and a project stops pinning by editing a file rather than by
calling an API.

So the root id encodes the project path (`pin:reprobuild:<root>`) and
`prunePinRoots` **re-derives** every pin root from the lock it names — forget
it, read the lock again, re-establish it only if the project still pins
something the store still has. `repro store gc` runs that pass before its
dead-set query, which is what makes "remove the pin, run gc" reclaim the
version with no bookkeeping step a user can forget. It is Nix's
indirect-gcroot rule, and it has that rule's consequence: a pin root whose
project is unreachable (an unmounted volume, a renamed directory) is dropped,
and its version becomes collectable while the lock still pins it.

## Tests

Run from the repo root via `just test`.

- `t_the_pin_lives_in_the_lock` — the pin is an ordinary locked dependency;
  every tamper shape is refused; resolution reads the lock and no other file.
- `t_removing_the_pin_makes_the_version_collectable` — two versions in one
  store, gc collecting exactly the unpinned one, a moved pin repointing its
  root.
- `t_the_provider_compiler_pin_lives_in_the_lock` — the compiler pin is an
  ordinary locked package; bare entries are not pins; install refuses a tree
  without `lib/system.nim`; its pin root is re-derived.
- `t_the_bootstrap_hands_over_only_to_a_different_pin` — every branch of
  `decideHandOver`, and the exact environment a hand-over passes on.
- `t_self_store_root_matches_the_store` — the launcher and the store resolve
  the same store root, including where both refuse.
- `t_each_pin_is_read_for_its_own_package_and_project` — an empty project
  root is no project wherever the process runs; `projectPinsFor` reports
  each pin for its own package and lock; an empty coordinate is not
  addressable rather than tampered; a VCS entry named `reprobuild` is not a
  pin; the archive, the remedy and the tamper diagnosis a pin carries.
- `t_a_pin_root_and_prefix_are_named_by_arithmetic` — a pin root names one
  project however its path is spelled; the compiler's prefix id; a 16-hex
  prefix an older build installed is found; the receipt names the adapter,
  image and lock identity.
- `t_the_hand_over_recognizes_the_pinned_image_by_identity` — exit codes 70
  and 72; a bare identity runs here; residency needs both images; a symlink
  to the pinned engine is the pinned engine; `applyEnvEdits`.
- `t_an_install_refuses_an_image_it_could_not_run` — each missing program
  and argument is refused through both install entry points; the result
  names the prefix the pin resolves to, and a second install finds it.
- `t_a_pin_root_holds_only_what_its_project_pins` — attach, re-attach and
  drop; a pin to an uninstalled or tampered version holds nothing; a root
  of another kind is left alone; only the self-host adapter's prefixes are
  listed.

The mutation pass these tests were written against is recorded in
[`docs/mutation-registers/2026-12-10-repro-selfhost.md`](../../docs/mutation-registers/2026-12-10-repro-selfhost.md).

The launcher itself is driven end to end by
`tests/integration/t_the_resolving_launcher_execs_the_pinned_image`, and the
engine's hand-over by
`tests/integration/t_the_bootstrap_hands_over_to_the_pinned_reprobuild`.
