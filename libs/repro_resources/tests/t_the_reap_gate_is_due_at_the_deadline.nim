## The reap gate's three boundaries, pinned on the predicate itself.
##
## `isReapable` documents its rules (reaper.nim):
##
##   * `force` reaps iff the record is still PRESENT;
##   * a live holder (a keep holder, or `holders[c] > now`) never reaps;
##   * otherwise a record is due iff `effectiveDeadline <= now`.
##
## The sweep tests in `t_l3_reaper.nim` always sweep well after or well
## before a deadline, so they cannot tell `<=` from `<`, or `>` from `>=`.
## An `immediate()` lease stamps `deadline = now` (lease.nim), so the
## boundary is the ordinary case for it, not a corner: at the moment its
## consume ends, an `immediate` state is due and its holder is not live.

import std/[options, tables, times, unittest]

import repro_resources

const At = 1_900_000_000

proc leasedRecord(holderDeadline, effective: Time): ResourceStateRecord =
  ## A present, leased state with one dated holder, renewed once.
  result = ResourceStateRecord(
    address: "state.db", typeId: "test.thing", present: true,
    keepHoldersKnown: true, lastRenewed: fromUnix(At - 60))
  result.holders["consumer"] = holderDeadline
  result.effectiveDeadline = some(effective)

suite "the reap gate is due AT the deadline, not after it":
  test "an `immediate` lease is due at the instant it was stamped":
    let now = fromUnix(At)
    # What `immediate()` writes for a consume that ended at `now`.
    let dl = deadlineFrom(immediate(), now)
    check dl == some(now)
    let rec = leasedRecord(dl.get, dl.get)
    check not hasLiveHolder(rec, now)
    check isReapable(rec, now)
    check selectReapable(@[rec], now).len == 1

  test "a holder whose deadline is now is not live; one a second later is":
    let now = fromUnix(At)
    check not hasLiveHolder(leasedRecord(now, now), now)
    let later = now + initDuration(seconds = 1)
    let rec = leasedRecord(later, later)
    check hasLiveHolder(rec, now)
    check not isReapable(rec, now)
    check isReapable(rec, later)

  test "a deadline one second in the future is not yet due":
    let now = fromUnix(At)
    # No dated holder left (it released), only the folded deadline.
    var rec = leasedRecord(now, now + initDuration(seconds = 1))
    rec.holders.clear()
    check not isReapable(rec, now)
    check isReapable(rec, now + initDuration(seconds = 1))

suite "a forced sweep reaps only what is still present":
  test "force selects a present record regardless of its lease":
    let now = fromUnix(At)
    let pinned = leasedRecord(now + initDuration(hours = 1),
                              now + initDuration(hours = 1))
    check not isReapable(pinned, now)
    check isReapable(pinned, now, force = true)

  test "force never selects a record that is already absent":
    let now = fromUnix(At)
    var gone = leasedRecord(now - initDuration(hours = 1),
                            now - initDuration(hours = 1))
    gone.present = false
    check not isReapable(gone, now, force = true)
    check selectReapable(@[gone], now, force = true).len == 0
