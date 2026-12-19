# Cache Key Schema

> **Status:** A3 P1 deliverable of the ReproOS generations and
> foreign-packages work. Documents the canonical encoding rules used
> to derive a 32-byte
> BLAKE3-256 cache-entry-key from a structured ``CacheEntryIdentity``
> tuple.

---

## Where this lives in code

- Public API: `libs/repro_binary_cache_client/src/repro_binary_cache_client/cache_key.nim`
- Canonical encoder: `libs/repro_binary_cache_server/src/repro_binary_cache_server/key.nim`
- Gate: `libs/repro_binary_cache_client/tests/t_a3_p1_cache_key.nim`

## The identity tuple

```nim
type CacheEntryIdentity = object
  packageName*: string         # e.g. "hex0", "gcc"
  packageVersion*: string      # e.g. "0.1.0", "15.2.0"
  selectedOptions*: TableRef[string, string]
  platform*: PlatformTriple    # cpu / os / abi / libcVariant
  toolchain*: ToolchainIdentity
                               # name / version / hostLdSoAbi /
                               # extraFingerprint
  depClosure*: seq[string]     # sorted-or-unsorted dep entry-key hex
  providerRevision*: string    # sha256 over the build script and the
                               # recipe files it consumes
```

## Canonical encoding rules

The encoder ``key.encodeCacheEntryKey`` produces a little-endian byte
sequence with the following shape:

```
u16-le formatVersion (== 1)
u32-le len || utf-8 bytes      packageName
u32-le len || utf-8 bytes      packageVersion
u32-le count
  for each option (SORTED by name lexicographically):
    u32-le len || name bytes
    u32-le len || value bytes
PlatformTriple:
  u32-le len || cpu
  u32-le len || os
  u32-le len || abi
  u32-le len || libcVariant
ToolchainIdentity:
  u32-le len || name
  u32-le len || version
  u32-le len || hostLdSoAbi
  u32-le len || extraFingerprint
32 bytes depClosureDigest      (BLAKE3-256 of the closure)
u32-le len || providerRevision
```

The 32-byte BLAKE3-256 digest of this byte sequence is the on-wire
``cacheEntryKey``. The lowercase-hex rendition (64 chars) is the URL
component on ``GET /manifests/<hex>``.

## Dep-closure normalisation

Before hashing the closure list:

1. Lowercase every dep hex.
2. Sort lexicographically.
3. De-duplicate adjacent equal values.
4. Encode as `u32-le count || (u32-le hex_len || hex bytes) per entry`.
5. BLAKE3-256 over the encoded bytes -> ``depClosureDigest``.

The closure digest is a single 32-byte field of the canonical
encoding, so a deep closure folds into a fixed-size key block.

## Determination rules per R4-R9 phase

Each ``build-*.sh`` script in
``recipes/bootstrap/{tcc-chain,kernel,systemd}/scripts/`` carries a
small identity-flag block that feeds the CLI:

```bash
cache_phase_prepare "${BASH_SOURCE[0]}" "${OUT_ABS}" \
  --package-name=<pkg> \
  --package-version=<ver> \
  --toolchain-name=<chain-name> \
  --toolchain-version=<chain-version> \
  --input=<recipe-file> ... \
  --env=<NAME> ... \
  --dep-key-file=<prev-phase-out>/.cache-key.hex ... \
  || exit $?
```

The ``cache_phase_prepare`` helper layers in three host-derived fields
that every R4-R9 phase shares:

- ``--toolchain-host-ldso``: from ``REPRO_HOST_LDSO_ABI``, defaults
  to ``glibc-host``.
- ``--toolchain-extra=host_gcc=<ver>``: ``gcc --version`` of the
  host toolchain. The R8 caveat "byte stability is conditional on
  host gcc 11.x" lives here — flipping to host gcc 13.x flips the
  cache key.
- ``--provider-revision``: sha256 over the build script and every
  recipe file it consumes: the patches it applies, the vendored
  archives it unpacks and the helper scripts it sources, each named
  by an ``--input``. A change to any of them (env flags, source
  pinning, build flow, a patch) flips the key. A missing input is an
  error, and callers cannot pass ``--provider-revision`` themselves.
- the environment variables ``cache-helper.sh`` names enter the
  identity by value, not by name, as ``--option=env.<NAME>=<value>``:
  each variable in ``CACHE_BUILD_ENV_VARS`` (the tool selections and
  flags that autoconf, make, gcc and binutils read, such as ``CC``,
  ``CFLAGS`` and ``LDFLAGS``, the reproducibility pins, ``DESTDIR`` and
  ``TAR_OPTIONS``), each exported variable whose name one of
  ``CACHE_BUILD_ENV_PATTERNS`` matches (autoconf's ``*_cv_*`` cache
  values, the ``*_FOR_BUILD`` and ``*_FOR_TARGET`` tool selections and
  the settings a Nix cc wrapper applies, such as ``NIX_CFLAGS_COMPILE``),
  and each ``--env`` the phase names, such as the kernel's ``LLVM`` and
  ``CROSS_COMPILE``. An unset variable and an empty one differ. A
  variable none of these names is not in the key, even when the build
  reads it (see "Known gaps").

A phase that builds on an earlier phase passes that phase's key file
as ``--dep-key-file``; the helper reads the key and passes it as
``--dep``. A missing, empty or malformed key file for a declared
earlier phase is an error, not an omitted dependency. So is a
``--dep-key-file`` that names the phase's own key file, which is never
an earlier phase's. ``wire-cache-into-build-scripts.py --check``
compares the generated identity blocks with its phase table.

A phase's key file, ``<out>/.cache-key.hex``, names the finished
output beside it. The phase's script writes it with a restored cache
hit, or in its postlude once the build has finished, and its prelude
first drops the one an earlier run left there: a build that clears its
output directory keeps its key for the next phase, and a run that stops
before its build finishes leaves no key file at all. ``--check`` holds
the hand-wired R4 scripts, which it does not render, to that order.

A key file is only ever named as a dependency when a wired script
writes it: a phase's script names its earlier phases by its own
arguments, or by fixed path for the outputs the R7 phases build on
(gcc 15.2, glibc and binutils-final, written by ``build-gcc-15.2.sh``,
``build-glibc.sh`` and ``build-binutils-tcc.sh`` given those output
directories, and each R7 phase's own prefix). ``--check`` refuses a
fixed dependency no wired script writes, and a phase table that names a
script the tree does not have.

Platform defaults to the host's ``uname -s`` (linux/darwin/windows)
with the matching ABI (gnu/empty/msvc); ``REPRO_HOST_OS`` /
``REPRO_HOST_ABI`` override.

### Known gaps

What reaches a build but is not in its key:

- ``build-util-linux.sh`` builds on the ncurses in
  ``/tmp/r7-build/ncurses``, which is built by hand: no wired script
  writes its key file, so util-linux's key does not cover it until a
  wired ``build-ncurses.sh`` exists.
- An environment variable that neither ``cache-helper.sh`` nor the
  phase's ``--env`` list names reaches the build without entering its
  key. A phase whose build reads one names it with ``--env``.
- The variables that locate the host's tools rather than configure the
  build are not keyed: ``PATH``, ``LD_LIBRARY_PATH``, ``LD_PRELOAD``,
  ``PERL5LIB``, ``PYTHONPATH`` and the like. The host toolchain enters
  the key only as ``--toolchain-host-ldso`` and ``host_gcc``.
- A variable that names a file or a directory, such as ``CONFIG_SITE``,
  ``PKG_CONFIG_PATH`` or the kernel's ``KCONFIG_CONFIG``, is keyed by
  its value, the path: a change to what the path holds leaves the key
  unchanged.

## Hard invariants

- **Two entries that are not interchangeable at runtime MUST NOT
  share one cache key.** The canonical encoding makes the key a
  deterministic function of the fields; the determination rules above
  make the fields complete, by covering every input that reaches the
  build, except the known gaps they list.
- **Sort-order invariance.** Options are sorted by name before
  encoding; insertion order does not perturb the derived key.
- **Determinism.** Identical identity tuples produce byte-identical
  canonical encodings and therefore byte-identical 32-byte digests.

## Compat-isolation gate

`tests/integration/binary_cache/t_a3_compat_isolation.sh` exercises
the host-toolchain flip directly:

```
K_A = derive(host_gcc=11.4.0, host_ldso=glibc-2.35)
K_B = derive(host_gcc=13.2.0, host_ldso=glibc-2.39)
assert K_A != K_B
```

Both cache entries coexist in the binary cache; a client running on
a host-gcc-11.4 workstation gets K_A, and a host-gcc-13 client gets
K_B. Neither can accidentally substitute the other's bytes.
