#!/usr/bin/env python3
"""Check the sibling clone list against both committed lock formats.

No network is needed: a commit's sibling bill of materials must be consistent
before any clone or build starts. Acknowledging an override with != does not
make a checkout usable by a consumer whose lock requires another revision.

Rules, for every entry with a ref (`name=ref` or `name!=ref`):

  * a sibling repro.lock pins is refused whatever the ref: it is listed as the
    bare `name`. `clone-siblings` resolves a bare name from the committed
    repro.lock, which is the source of truth for that revision, so a ref here
    is a second record of it -- one that `repro lock update` does not move and
    that therefore drifts. A branch or tag is wrong for another reason too: the
    engine refuses a cross-repo producer at any commit but the locked one, so
    such a clone works only while the branch happens to sit on the lock;
  * a 40-hex `ref` for a sibling only flake.lock pins (direct root inputs
    only) must equal that lock's revision;
  * a branch or tag of a sibling only flake.lock names may follow a branch:
    several entries do so on purpose, and their comments say why;
  * a sibling the flake DERIVES rather than locks by name -- CodeTracer, read
    from the organisation's pin (pins/codetracer.json in
    metacraft-github-actions), and codetracer-trace-format-nim, the revision
    that CodeTracer revision's repro.lock names (nix/codetracer-pin.nix) --
    must be listed exactly once, as `name=<that revision>`. clone-siblings
    cannot read the pin, so the revision is written out, and this rule is
    what moves the entry when `nix flake update metacraft-github-actions`
    moves the pin. The revisions come from evaluating the flake
    (`flake_derived`), the same evaluation the build uses; the flake check
    `ct-trace-format-pin-coherence` asks the same question in CI's Nix Build
    job.

A bare `name` entry carries no ref and is resolved by the clone action, so it
is not checked here.

One rule is about the two locks themselves, not the clone list:

  * a sibling repro.lock pins that must be runquota's own revision
    (RUNQUOTA_COUPLED: nim-shm-lease, and the reprobuild-packages catalog, which
    one compile must select once for every module) is pinned at the revision
    flake.lock records as the `runquota-src` node's input for it.
    The pre-commit lock refresh re-pins every sibling from its checkout, so the
    two pins can part, and nothing compared them. The rule does not say which
    side moves: when reprobuild's pin is the newer one (a sibling fix it already
    took), runquota should follow; reprobuild moves back only when runquota's
    pin is the newer one. A coupled sibling repro.lock pins with no runquota
    revision recorded in flake.lock is an error, not a pass. One exact pair per
    sibling may be report-only (REPORT_ONLY_PAIRS) while the other side has not
    moved yet; any other pair is an error.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tomllib

SHA = re.compile(r'[0-9a-fA-F]{40}')

# Siblings repro.lock pins that must be runquota's own revision, each with the name of the input of
# flake.lock's `runquota-src` node that records runquota's revision of it: nim-shm-lease and the
# package catalog. One compile selects each of them once for every module it reads.
RUNQUOTA_COUPLED = {'nim-shm-lease': 'nim-shm-lease', 'reprobuild-packages': 'runquota-package-catalog'}

# REPORT-ONLY PAIRS: for a coupled sibling, one exact (repro.lock revision, runquota-src revision)
# pair that is reported and must not fail the lint while the other side has not moved yet. Every
# other mismatch of that sibling is an error, so each exception ends by itself when either side
# moves, including reprobuild moving backwards.
#  - nim-shm-lease: reprobuild pins 034e641d, which adds obsring's handling of shm-queue's
#    prExhausted; runquota still pins its parent 41089ceb, which lacks it.
#  - reprobuild-packages: reprobuild pins the catalog at 841891bc, newer than runquota's 18723add.
REPORT_ONLY_PAIRS = {
    'nim-shm-lease': ('034e641df1a3e81ca05e356e399c862ef66c3951', '41089ceb88875a2fec2a090b9c7c27cf7515fe0a',
                      'until runquota pins nim-shm-lease 034e641d or later; runquota should follow'),
    'reprobuild-packages': ('841891bc1a7aad621d02d7a294cd29a62d6fb1b8', '18723addd9d2b6a63eb76f3689eda7b4055a3650',
                            'until runquota and reprobuild-test-adapters pin reprobuild-packages 841891bc or '
                            'later; they should follow'),
}
NOTICES: list[str] = []
# Each coupled sibling's runquota revision as the last check() found it in flake.lock.
COUPLED_FOUND: dict[str, str] = {}

# The siblings the flake derives from the CodeTracer pin, and the attribute of
# `packages.<system>.default.sources` that carries each one's revision.
DERIVED_SOURCES = {
    'codetracer': 'codetracerSrc',
    'codetracer-trace-format-nim': 'ctTraceFormatSrc',
}


def sibling_repos_entries(text: str) -> list[tuple[int, str]]:
    """``(line number, token)`` for every entry of a ``.github/sibling-repos``
    text, read as the shared ``clone-siblings`` action reads it
    (metacraft-github-actions ``clone-siblings/clone-siblings.sh``): a ``#``
    comment runs to the end of its line wherever it starts, and what is left
    is split on whitespace, so one line may hold several entries. A token is
    ``name``, ``name=ref`` or ``name!=ref``. The engine's reader is
    ``siblingReposEntries`` (``libs/repro_core/src/repro_core/
    sibling_source_policy.nim``); the two must agree.
    """
    return [(number, token)
            for number, raw in enumerate(text.splitlines(), 1)
            for token in raw.split('#', 1)[0].split()]


def parse_derived(text: str) -> dict[str, str]:
    """Validate `nix eval --json` output: every derived sibling, a 40-hex rev."""
    data = json.loads(text)
    if not isinstance(data, dict) or set(data) != set(DERIVED_SOURCES):
        raise ValueError(f'the flake evaluation names {sorted(data) if isinstance(data, dict) else data!r}, '
                         f'expected exactly {sorted(DERIVED_SOURCES)}')
    for name, rev in data.items():
        if not isinstance(rev, str) or not SHA.fullmatch(rev):
            raise ValueError(f'the flake evaluation gives {name} the revision {rev!r}, not a 40-hex commit')
    return data


def flake_derived(root: Path, nix: str = 'nix') -> dict[str, str]:
    """The revisions the flake derives for DERIVED_SOURCES, as its lock stands.

    No `--override-input`: an override is a developer's working tree, while
    `.github/sibling-repos` must name what the committed lock resolves to.
    """
    def run(*args: str) -> str:
        return subprocess.run([nix, *args], cwd=root, check=True, text=True,
                              stdout=subprocess.PIPE).stdout
    system = run('eval', '--impure', '--raw', '--expr', 'builtins.currentSystem')
    fields = ' '.join(f'"{name}" = s.{attr}.rev;' for name, attr in DERIVED_SOURCES.items())
    return parse_derived(run('eval', '--json', '--no-update-lock-file',
                             f'.#packages.{system}.default.sources',
                             '--apply', f's: {{ {fields} }}'))


def check(root: Path, derived: dict[str, str] | None = None) -> list[str]:
    """Return named mismatches for every explicit SHA and every matching lock.

    `derived` maps each sibling the flake derives (rather than locks by name)
    to its revision; see `flake_derived`.
    """
    locked = {}
    repro = root / 'repro.lock'
    if repro.exists():
        data = tomllib.loads(repro.read_text())
        for dep in data.get('lock', {}).get('deps', []):
            if dep.get('coord_kind') == 'vcs' and dep.get('revision'):
                locked.setdefault(dep['name'], []).append(('repro.lock', dep['revision']))
    flake = root / 'flake.lock'
    if flake.exists():
        data = json.loads(flake.read_text())
        # Use the repository coordinate, not the input alias (often *-src).
        # Transitive inputs can carry other versions of a repo: only direct
        # root inputs describe the source this project's dev shell consumes.
        nodes = data['nodes']
        for node_id in nodes[data['root']].get('inputs', {}).values():
            if not isinstance(node_id, str):
                continue  # follows input; it is not an independent source pin
            pin = nodes[node_id].get('locked', {})
            if pin.get('type') == 'github' and pin.get('owner') == 'metacraft-labs' and pin.get('rev'):
                locked.setdefault(pin['repo'], []).append(('flake.lock', pin['rev']))
    errors = []
    NOTICES.clear()
    coupled = {}
    if flake.exists():
        nodes = data['nodes']
        runquota_node = nodes[data['root']].get('inputs', {}).get('runquota-src')
        if isinstance(runquota_node, str):
            for name, input_name in RUNQUOTA_COUPLED.items():
                node_id = nodes[runquota_node].get('inputs', {}).get(input_name)
                if isinstance(node_id, list):
                    # a follows path: resolve it from the root, as nix does
                    target = data['root']
                    for hop in node_id:
                        target = nodes[target]['inputs'][hop]
                    node_id = target
                if isinstance(node_id, str):
                    rev = nodes[node_id].get('locked', {}).get('rev')
                    if rev:
                        coupled[name] = rev
    COUPLED_FOUND.clear()
    COUPLED_FOUND.update(coupled)
    # A coupled sibling repro.lock pins must be compared: when flake.lock does not record runquota's
    # revision of it, that is an error, never a silent pass.
    for name, input_name in sorted(RUNQUOTA_COUPLED.items()):
        if name not in coupled and any(source == 'repro.lock' for source, _ in locked.get(name, [])):
            errors.append(f'repro.lock pins {name}, but flake.lock has no runquota-src root input with a '
                          f'locked {input_name} input, so it cannot be compared with runquota\'s revision')
    for name, expected in sorted(coupled.items()):
        for source, revision in locked.get(name, []):
            if source == 'repro.lock' and revision.lower() != expected.lower():
                pair = REPORT_ONLY_PAIRS.get(name)
                if pair and (revision.lower(), expected.lower()) == (pair[0], pair[1]):
                    NOTICES.append(f'WARNING (report-only pair): repro.lock pins {name} at {revision}, '
                                   f'runquota-src at {expected}. This exact pair stays report-only '
                                   f'{pair[2]}; any other pair is an error')
                    continue
                errors.append(f'repro.lock pins {name} at {revision}, but runquota-src pins it at '
                              f'{expected} (flake.lock, the runquota-src node\'s input '
                              f'{RUNQUOTA_COUPLED[name]}); the two must be one revision. If '
                              f'{revision} is ahead of {expected}, runquota should follow: move '
                              f'runquota\'s pin forward, then update runquota-src here. Move '
                              f'repro.lock back (`repro lock refresh --allow-pin-regression={name}` '
                              f'over a checkout at {expected}) only if {expected} is the newer one')
    derived = derived or {}
    listed = {name: [] for name in derived}
    for number, entry in sibling_repos_entries((root / '.github/sibling-repos').read_text()):
        name, _, revision = entry.partition('=')
        name = name.removesuffix('!')
        if not name:
            # `a != b` is three tokens to clone-siblings, the middle one
            # naming no repository; the author meant one entry.
            errors.append(f'.github/sibling-repos:{number}: `{entry}` names no sibling: '
                          f'clone-siblings splits entries on whitespace, so write '
                          f'`name=ref` / `name!=ref` with no spaces around the `=`')
            continue
        if name in derived:
            listed[name].append((number, revision))
        if '=' not in entry:
            continue
        pinned = [expected for source, expected in locked.get(name, []) if source == 'repro.lock']
        if pinned:
            errors.append(f'.github/sibling-repos:{number}: {name}={revision}: repro.lock pins '
                          f'{name} at revision {pinned[0]}, and clone-siblings resolves a bare '
                          f'name from repro.lock, so list it as the bare name `{name}`')
            continue
        if not SHA.fullmatch(revision):
            continue
        for source, expected in locked.get(name, []):
            if revision.lower() != expected.lower():
                errors.append(f'.github/sibling-repos:{number}: {name}={revision} conflicts with '
                              f'{source} revision {expected}')
    for name, expected in derived.items():
        found = listed[name]
        if len(found) != 1:
            errors.append(f'.github/sibling-repos lists {name} {len(found)} times; list it exactly '
                          f'once, as `{name}={expected}` (the revision the flake derives from the '
                          f'CodeTracer pin)')
        elif found[0][1].lower() != expected.lower():
            number, revision = found[0]
            errors.append(f'.github/sibling-repos:{number}: {name}={revision or "<bare>"}, but the '
                          f'flake derives {name} at {expected} from the CodeTracer pin '
                          f'(pins/codetracer.json in metacraft-github-actions); set `{name}={expected}`')
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', nargs='?', type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    try:
        derived = flake_derived(args.root)
        errors = check(args.root, derived)
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        print(f'FAIL: cannot validate sibling lock pins: {error}', file=sys.stderr)
        return 1
    for notice in NOTICES:
        print(notice, file=sys.stderr)
    if errors:
        print('\n'.join(f'FAIL: {error}' for error in errors), file=sys.stderr)
        return 1
    print('ok: repro.lock siblings are listed bare, explicit commit pins match flake.lock, and '
          + ', '.join(f'{name}={rev[:12]}' for name, rev in sorted(derived.items()))
          + ' match the CodeTracer pin')
    return 0


if __name__ == '__main__':
    sys.exit(main())
