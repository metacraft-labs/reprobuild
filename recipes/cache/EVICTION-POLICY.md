# Binary-cache eviction policy

## Goals

The repro-binary-cache server's CAS directory grows monotonically as
producers publish new entries. Without eviction the on-disk footprint
would consume every byte of the host's storage budget within weeks.
The policy below keeps the footprint bounded while never sacrificing
the bootstrap-critical entries (hex0, gcc, glibc, kernel, systemd).

## Caps

The eviction policy enforces two caps:

  * **Soft cap (default 50 GiB).** After every successful publish,
    if the on-disk footprint exceeds this value the policy evicts
    the least recently used unpinned blobs (see "LRU ordering")
    until the footprint is back below cap. The payloads of the entry
    just published are never evicted by the sweep that publish runs,
    so an entry larger than the soft cap leaves the cache over it
    until a later publish. The sweep (`enforceSoftCap` in
    `libs/repro_binary_cache_server/src/repro_binary_cache_server/server.nim`)
    runs at the end of the publish, before its response, so the
    next request sees a cache back under the cap. It does not yield
    to the event loop, so no other request runs during it; a payload
    already streaming to a client stays readable, because the GET
    handler opens the blob before it answers.
  * **Hard cap (default 100 GiB).** Synchronous. The publish handler
    rejects an incoming write whose projected post-publish footprint
    would exceed this value, after a soft-cap sweep if the cache was
    over that cap. The producer sees a structured `507
    Insufficient Storage` response. The projection is conservative:
    the handler sums the byte sizes of the multipart `payload` parts
    BEFORE any `storeCasBlob` call, so a rejected publish stores
    nothing; the sweep that preceded the rejection may have evicted
    other entries down to the soft cap. The conservativeness double-counts
    a duplicate payload that is already in the CAS — this is
    intentional, so an attacker can't trickle-publish duplicates to
    keep the daemon arbitrarily close to its hard cap without
    triggering a cap response. A future milestone may switch to a
    dedup-aware projection when the threat-model gate relaxes.

Operators tune the caps via environment variables on the
`repro-binary-cache` daemon:

  * `REPRO_BINARY_CACHE_SOFT_CAP_BYTES` (default `53687091200`)
  * `REPRO_BINARY_CACHE_HARD_CAP_BYTES` (default `107374182400`)
  * `REPRO_BINARY_CACHE_PIN_LIST`: the pin list (below), a file or a
    directory of pin-list files. Unset, nothing is pinned.

On NixOS the module `services.mcl-repro-binary-cache` sets them from
`softCapBytes`, `hardCapBytes` and `pinListPath`. `pinListPath` is a path
on the host, read in place at every sweep; it must be readable by the
unit's DynamicUser and lie outside `/home`, `/root`, `/run/user`, `/tmp`
and `/var/tmp`, which the hardened unit cannot see (the module asserts
this).

## LRU ordering

Blobs are evicted in the order of their **last use**, least recent
first. A blob's last use is the later of:

  * the time it was written (its file's mtime), and
  * its recorded use: a row in the `cas_use` table of the store index
    (`<root>/store/index.db`), written by `touchCasBlob`.

The server records a use when a client reads the blob
(`GET /payloads/<digest>`) and when a producer publishes it again. It
records at most one use per blob per minute
(`PayloadUseResolutionSeconds` in `server.nim`), and a use that finds
the index busy is dropped rather than delay the request. Reading a
manifest is not a use of its payloads.

File times do not carry uses. `atime` is unreliable on Windows and on
Linux mounted with `noatime`, and a blob's `mtime` is never moved,
because the store may share the file's inode with a build output whose
times must not change.

The sweep walks the CAS shard directories and reads the `cas_use` table
once per call. Evicting a blob removes its row.

## What the cache answers for an evicted entry

Eviction removes payload blobs. An entry that names an evicted blob is
**absent**: `GET /manifests/<key>` answers 404, as `GET
/payloads/<digest>` does, so a client takes it for an ordinary miss and
not for a damaged entry. When several entries share the evicted blob,
all of them are absent. An entry that only depends on an evicted one
(`depReferences`) stays served; pin an entry key to keep its whole
closure.

The manifest file stays under `manifests/`. It records which producer
owns the entry key, and that outlasts the payload: another producer's
publish of the key is still refused (409), so filling the cache is not a
way to take over somebody's entry. The producer itself may publish the
entry again:

  * the same content restores it (`unchanged`);
  * different content replaces it (`replaced`), as for an entry that is
    served, only when the publish names the stored manifest. The 404
    carries that manifest's digest in `X-Repro-Evicted-Manifest`, and
    `repro cache publish --replace` sends it as `evicted:<digest>`. The
    cache refuses that name when the entry has been restored in the
    meantime. It also refuses a manifest that was not signed after the
    stored one, evicted or not; to put earlier content back, sign it
    again. Signing times are whole seconds, so a replacement has to wait
    for the next one. The old manifest is kept under `replaced/`.

To give the key to another producer, remove the manifest file.

The soft cap does not count manifests, and no sweep removes them, so
`manifests/` grows with the number of entry keys ever published. A
manifest is a few hundred bytes plus 32 per dependency.

## Pin protection

The file `recipes/cache/pinned-entries.txt` lists pinned entries by
binary-cache entry-key hex (one per line; `#` comments tolerated;
case-insensitive). A pin protects the entry's whole closure: its
manifest, its payload blobs and, transitively, every entry its
manifest names in `depReferences`, with their manifests and payloads.
A line may also be a payload's BLAKE3 digest, which pins that blob
alone. The daemon reads the pin list named by
`REPRO_BINARY_CACHE_PIN_LIST` and resolves the closures
(`resolvePins` in `index.nim`) at every sweep, and an eviction sweep
never removes a blob in a pinned closure, even when it is the least
recently used blob in the store. An entry key pinned before its entry is
published protects the entry from the first sweep after it is.

`REPRO_BINARY_CACHE_PIN_LIST` may name a directory instead of a file:
every regular file in it whose name does not start with `.` is a pin
list, and the pins are their union. A generator then keeps one file
per source (a committed lock, a retained generation) and replaces each
by writing a `.`-prefixed temporary file and renaming it. When the pin
list (or any file in the directory) cannot be read, the sweep does not
run and the daemon logs why: evicting without the pins would drop
exactly what they keep.

A committed lock against an apt archive with no snapshot service
(ReproOS Add-On Mode §8.3 item 1) is kept by pinning its `.deb`
copies: `repro-harvest-apt --print-pin-keys <lock>` prints one entry-key
line per copy, and `repro-harvest-apt --publish-lock <lock> --pin-list
<file>` adds them to `<file>` before it copies. `repro-harvest-apt
--verify-lock-copies <lock>` exits non-zero naming every copy the cache
cannot serve. The initial set covers the R4-R9 bootstrap
chain — re-bootstrapping any of these from scratch is expensive
(hex0 requires the upstream stage0-posix repository; gcc-15.2.0
takes ~90 min wall-clock per host variant; kernel + systemd are
~25-30 min combined).

### Adding / removing pins

To pin a new entry:

  1. Resolve its binary-cache entry-key hex (e.g. via
     `repro-binary-cache-client derive-key`).
  2. Append the entry-key hex to `pinned-entries.txt` with a comment
     line above.
  3. Nothing else: the next sweep reads the list again. Replace the
     file by a rename, so a sweep never reads half of it.

To unpin an entry: delete its line from `pinned-entries.txt`. The next
eviction sweep may evict the entry if it is now the least recently used
unpinned blob and the cap is exceeded.

## Monitoring

The policy exposes a structured report on each eviction sweep:

```
LruEvictionReport
  bytesBefore       int64
  bytesAfter        int64
  evictedCount      int
  evictedBytes      int64
  evictedKeys       seq[string]    # hex digests evicted (in order)
  skippedPinned     int            # pinned, or just published, and kept
```

The daemon logs this report to stderr at INFO level after every
sweep. The metrics endpoint (TODO; sitting beside the existing
healthz route) will surface the same numbers as a Prometheus gauge:

  * `repro_binary_cache_footprint_bytes`
  * `repro_binary_cache_evictions_total{reason="soft_cap"}`
  * `repro_binary_cache_pinned_blob_count`

Operators alert on `footprint_bytes` approaching the hard cap and
on `evictions_total` rate-of-change spikes (a publisher loop bug
would manifest as continuous evictions).

## Threat model

The pin list is a privileged file: a tampered entry that pinned a
non-existent (or attacker-controlled) digest would let stale or
malicious bytes survive indefinitely. The file MUST be owned by
the daemon's user with mode `0600`; deployment scripts under
`recipes/cache/setup-repro-cache.ps1` set the permission during
provisioning.

## See also

  * `libs/repro_local_store/src/repro_local_store/lru_eviction.nim` —
    the policy implementation.
  * `libs/repro_local_store/tests/t_a4_p4_eviction.nim` — the unit
    test gate.
  * `libs/repro_binary_cache_server/tests/t_soft_cap_evicts_least_recently_used_whole_entries.nim`
    — the order, and what is served and may be published after an
    eviction, against a real server.
  * `tests/integration/binary_cache/t_a4_p5_parallel_closure.sh` —
    the integration gate for the parallel-build workload that the
    eviction policy keeps tractable in production.
