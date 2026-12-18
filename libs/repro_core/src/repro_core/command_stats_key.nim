## A RunQuota command stats key that fits RunQuota's limit.
##
## RunQuota groups every row it records, and learns every lease estimate, by
## the command stats key (``command_stats_id``) a lease is requested under.
## Its protocol carries at most ``MaxCommandStatsKeyBytes`` of it: the
## decoder cuts a longer key to that length without an error
## (``MaxCommandStatsIdBytes`` in runquota's ``runquota_protocol``). Two keys
## that share their first 64 bytes would then become one key, and the
## durations, peak memory and learned lease size of two different things
## would be pooled under it with nothing to say so.
##
## ``boundedCommandStatsKey`` is the one rule every reprobuild key builder
## applies before a key reaches RunQuota: a key that fits is used verbatim,
## because a readable key is worth having, and a longer one keeps a prefix,
## then ``~`` and a hash of the whole key, so the discriminator depends on
## the part that was cut.
##
## This module depends on nothing but ``std/strutils``, so the recipe-side
## and runner-side libraries that build keys can share it without pulling in
## RunQuota's client.

import std/strutils

const MaxCommandStatsKeyBytes* = 64
  ## RunQuota's limit for a command stats key (``MaxCommandStatsIdBytes``
  ## in runquota's ``runquota_protocol``). Kept as a value rather than
  ## imported so this module pulls in no RunQuota code; the tests that use
  ## it assert it equals RunQuota's constant.

const CommandStatsKeyDigestChars* = 16
  ## Lowercase hex digits of the whole key's hash a shortened key ends with.

proc fnv1a64Hex(text: string): string =
  ## FNV-1a, 64-bit (http://www.isthe.com/chongo/tech/comp/fnv/), as
  ## ``CommandStatsKeyDigestChars`` lowercase hex digits. Used instead of
  ## ``std/hashes`` because RunQuota stores the key across reprobuild builds,
  ## and ``hash(string)`` may change between Nim versions.
  var h = 0xcbf29ce484222325'u64
  for ch in text:
    h = h xor uint64(ord(ch))
    h = h * 0x100000001b3'u64
  toHex(h, CommandStatsKeyDigestChars).toLowerAscii()

proc boundedCommandStatsKey*(key: string): string =
  ## ``key`` when it is at most ``MaxCommandStatsKeyBytes`` long. A longer
  ## key keeps its first ``MaxCommandStatsKeyBytes - 1 -
  ## CommandStatsKeyDigestChars`` bytes, then ``~`` and the FNV-1a hash of
  ## the whole key, so the result is exactly ``MaxCommandStatsKeyBytes``
  ## long, stable across runs and hosts, and two long keys that share a
  ## prefix still differ.
  ##
  ## The cut is at a byte, not at a character boundary: RunQuota carries
  ## the key as bytes, and a key is matched exactly, never displayed as
  ## decoded text by this side.
  if key.len <= MaxCommandStatsKeyBytes:
    return key
  key[0 ..< MaxCommandStatsKeyBytes - 1 - CommandStatsKeyDigestChars] &
    "~" & fnv1a64Hex(key)
