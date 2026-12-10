## repro_core/command_stats_id — keeping a RunQuota command stats id within
## RunQuota's limit without merging two ids into one.
##
## RunQuota keys every statistic it learns (durations, peak memory, the lease
## size it estimates) by the command stats id a run sends, and accepts at most
## `MaxCommandStatsIdBytes` bytes of it. Its protocol encoder cuts a longer id
## to that length without an error, so two ids that share their first 64 bytes
## would silently become one key and every figure learned for them a blend.
##
## An id that fits is therefore used verbatim, because a readable key is worth
## having; a longer one keeps a prefix and ends in `~` and a hash, so two long
## ids that share a prefix still differ, and the same id always gets the same
## bounded form. Every producer of a command stats id that can grow past the
## limit goes through `boundCommandStatsId`.
##
## This module imports nothing from RunQuota, so the recipe-side code that
## builds an id does not link the RunQuota client.

import std/strutils

const MaxCommandStatsIdBytes* = 64
  ## RunQuota's limit for a command stats id (`MaxCommandStatsIdBytes` in
  ## runquota's `runquota_protocol`). Kept as a value rather than imported,
  ## for the reason in the module header.

proc fnv1a64Hex*(text: string): string =
  ## FNV-1a, 64-bit, of `text` as sixteen lower-case hex digits
  ## (http://www.isthe.com/chongo/tech/comp/fnv/). Used instead of
  ## `std/hashes` because RunQuota stores the id across builds and
  ## `hash(string)` may change between Nim versions.
  var h = 0xcbf29ce484222325'u64
  for ch in text:
    h = h xor uint64(ord(ch))
    h = h * 0x100000001b3'u64
  toHex(h, 16).toLowerAscii()

proc boundCommandStatsId*(id, digest: string): string =
  ## `id` itself when it fits `MaxCommandStatsIdBytes`; otherwise as much of
  ## its start as leaves room for `~` and `digest`, then `~` and `digest`.
  ## `digest` must stand for the whole of what `id` names (a hash of it),
  ## so that the part that is cut still tells two ids apart.
  doAssert digest.len > 0 and digest.len < MaxCommandStatsIdBytes - 1,
    "a command stats id digest must leave room for a prefix"
  if id.len <= MaxCommandStatsIdBytes:
    return id
  id[0 ..< MaxCommandStatsIdBytes - 1 - digest.len] & "~" & digest

proc boundCommandStatsId*(id: string): string =
  ## `id` itself when it fits; otherwise its first 47 bytes, `~` and the
  ## 64-bit FNV-1a hash of the whole of `id` (`fnv1a64Hex`).
  if id.len <= MaxCommandStatsIdBytes:
    return id
  boundCommandStatsId(id, fnv1a64Hex(id))
