## Which cache entries a use may be served on THIS host
## (`hostBoundUse`, `servableOnThisHost`).
##
## The class of a use is the STRICTER of the class the entry records (an
## entry that records none counts as `weak`) and the class of the edge
## reading it. A `host-bound` or `volatile` use is served only an entry that
## records this host's fingerprint; every other use is servable wherever the
## entry was made. These are pure functions over a record, so each case
## builds the record it needs: no store, no clock, no I/O.

import std/unittest
import repro_core/edge_determinism
import repro_local_store

proc entry(class: EdgeDeterminism; host = ""): ActionResultRecord =
  result.determinism = declaredDeterminism(class)
  if host.len > 0:
    result.determinism.hostFingerprint = host

const OtherHost = "machine-id=0000 host=elsewhere os=none arch=none"

suite "a host-bound use is served only an entry made on this host":

  test "a host-bound entry made here is served to a host-bound use":
    check entry(edHostBound).determinism.hostFingerprint == hostFingerprint()
    check entry(edHostBound).servableOnThisHost(edHostBound)
    check entry(edVolatile).servableOnThisHost(edVolatile)

  test "a host-bound entry made on another host is not served":
    check not entry(edHostBound, OtherHost).servableOnThisHost(edHostBound)
    check not entry(edVolatile, OtherHost).servableOnThisHost(edWeak)

  test "the use takes the stricter of the entry's class and the reader's":
    check entry(edWeak).hostBoundUse(edHostBound) == edHostBound
    check entry(edHostBound).hostBoundUse(edWeak) == edHostBound
    check entry(edStrong).hostBoundUse(edWeak) == edWeak
    # An entry recording no class counts as weak.
    check ActionResultRecord().hostBoundUse(edStrong) == edWeak

  test "a host-bound reader makes even a weak entry host-checked":
    # The entry itself would cross machines; the edge reading it would not.
    check not entry(edWeak, OtherHost).servableOnThisHost(edHostBound)
    check entry(edWeak).servableOnThisHost(edHostBound)

  test "an entry recording no class is not served to a host-bound use":
    check not ActionResultRecord().servableOnThisHost(edHostBound)

  test "a use that may cross machines is served wherever the entry was made":
    check entry(edStrong, OtherHost).servableOnThisHost(edWeak)
    check entry(edWeak, OtherHost).servableOnThisHost(edStrong)
    check ActionResultRecord().servableOnThisHost(edWeak)
