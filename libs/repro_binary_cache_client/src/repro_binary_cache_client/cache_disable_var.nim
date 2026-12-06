## The name of the variable that turns every in-process binary-cache path off.
##
## It is its own module, with no imports, so code that needs only the name
## (a test fixture that scopes the variable, for one) does not compile the
## cache client and the local store behind it. `caches_config` re-exports it
## beside `binaryCacheDisabled`, the only reading of its value.

const BinaryCacheDisableVar* = "REPRO_CACHE_DISABLE"
  ## Turns every in-process substitute and publish path off. Read it only
  ## through ``binaryCacheDisabled``: every path must agree on which values
  ## disable. A second reading is how they once stopped agreeing: the
  ## ``repro build`` publisher took any non-empty value, ``0`` included, as
  ## "off" while every other path took ``0`` as "on".
