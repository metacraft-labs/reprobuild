## `listQuarantine` on a file name whose escape is cut short.
##
## A quarantined record's file name is `<escaped address>.rec.<s>-<pid>-<n>`,
## and `%XX` is the only escape in the address part. Anything in
## `quarantine/` that is not such a name is listed as UNIDENTIFIED, so that
## `repro reap` reports it and a consume stays refused until an operator
## resolves it (resources-and-state.md, "The reaper"). A name whose last
## escape is missing a digit is exactly such an entry: an operator who
## renamed a file by hand, or a copy cut short. The listing must report it,
## not fail on it.

import std/[os, tempfiles, unittest]

import repro_resources

proc quarantineWith(names: openArray[string]): string =
  result = createTempDir("quarantine-name-", "")
  createDir(result / "quarantine")
  for name in names:
    writeFile(result / "quarantine" / name, "bytes kept")

suite "a quarantined name with a cut-short escape is unidentified":
  test "one hex digit before the record suffix":
    let root = quarantineWith(["state%4.rec.1-2-3"])
    defer: removeDir(root)
    let listing = listQuarantine(root)
    check listing.addresses.len == 0
    check listing.unidentified == @[root / "quarantine" / "state%4.rec.1-2-3"]

  test "a bare percent sign before the record suffix":
    let root = quarantineWith(["state%.rec.1-2-3"])
    defer: removeDir(root)
    let listing = listQuarantine(root)
    check listing.addresses.len == 0
    check listing.unidentified.len == 1

  test "a complete escape beside it is still recovered":
    let root = quarantineWith(["state%2Fdb.rec.1-2-3", "state%4.rec.4-5-6"])
    defer: removeDir(root)
    let listing = listQuarantine(root)
    check listing.addresses.len == 1
    check listing.addresses[0].address == "state/db"
    check listing.unidentified == @[root / "quarantine" / "state%4.rec.4-5-6"]
