## The rules the per-release managed-hook contract records obey, and the
## committed records themselves (``managed_hook_releases.nim``; the behaviour
## they drive is described in ``docs/user-guide/workspace-locking.md``).
##
## The rules run at compile time over the committed records (a violation fails
## the build) and in the release step's validator; this pins what each rule
## accepts and refuses, on literal records, and that the committed file
## satisfies them. Pure: no files written, no processes.

import std/[os, strutils, tables, unittest]

import repro_cli_support/managed_hook_releases

proc tok(hook, digest: string): string =
  ManagedHookTokenPrefix & hook & "." & digest

const
  a1 = "1111111111111111"
  a2 = "2222222222222222"
  a3 = "3333333333333333"

proc recordsOf(lines: varargs[string]): seq[ReleaseContractRecord] =
  let parsed = parseReleaseContractRecords(lines.join("\n"))
  doAssert parsed.errors.len == 0, parsed.errors.join("; ")
  parsed.records

suite "managed-hook release contract records":

  test "t_managed_hook_release_records_parse_and_reject_malformed_lines":
    let ok = parseReleaseContractRecords(
      "# comment\n\nv0.2.0 " & tok("pre-push", a1) & "\n")
    check ok.errors.len == 0
    check ok.records.len == 1
    check ok.records[0].hook == "pre-push"
    check ok.records[0].release == "v0.2.0"
    for bad in ["v0.2 " & tok("pre-push", a1),            # not a release tag
                "0.2.0 " & tok("pre-push", a1),           # no leading v
                "v0.2.0 reprobuild.managed-hook.v1.pre-push.xyz",  # digest
                "v0.2.0 something.else.pre-push." & a1,   # namespace
                "v0.2.0",                                 # no token
                "v0.2.0 " & tok("pre-push", a1) & " extra"]:
      let parsed = parseReleaseContractRecords(bad)
      checkpoint(bad)
      check parsed.errors.len == 1
      check parsed.records.len == 0

  test "t_managed_hook_release_records_order_releases_by_version":
    check cmpRelease("v0.2.9", "v0.2.10") < 0
    check cmpRelease("v0.10.0", "v0.9.99") > 0
    check cmpRelease("v1.0.0", "v1.0.0") == 0

  test "t_managed_hook_release_records_refuse_a_superseded_token_returning":
    # a1 -> a2 -> a1: a1 was replaced by v0.2.1 and comes back in v0.2.2.
    let returning = recordsOf(
      "v0.2.0 " & tok("pre-push", a1),
      "v0.2.1 " & tok("pre-push", a2),
      "v0.2.2 " & tok("pre-push", a1))
    let violations = releaseContractRecordViolations(returning)
    checkpoint(violations.join("\n"))
    check violations.len == 1
    check "superseded token never returns" in violations[0]
    check "v0.2.2" in violations[0]
    # Order in the FILE does not matter, version order does.
    let shuffled = recordsOf(
      "v0.2.2 " & tok("pre-push", a1),
      "v0.2.0 " & tok("pre-push", a1),
      "v0.2.1 " & tok("pre-push", a2))
    check releaseContractRecordViolations(shuffled).len == 1
    # Negative control: a token kept across releases, then replaced for good,
    # and the same digest under another hook, are all fine.
    let fine = recordsOf(
      "v0.2.0 " & tok("pre-push", a1),
      "v0.2.1 " & tok("pre-push", a1),
      "v0.2.2 " & tok("pre-push", a2),
      "v0.2.3 " & tok("pre-push", a3),
      "v0.2.3 " & tok("post-commit", a1))
    check releaseContractRecordViolations(fine).len == 0

  test "t_managed_hook_release_records_refuse_two_tokens_for_one_release":
    let twice = recordsOf(
      "v0.2.0 " & tok("pre-push", a1),
      "v0.2.0 " & tok("pre-push", a2))
    let violations = releaseContractRecordViolations(twice)
    check violations.len == 1
    check "two tokens" in violations[0]

  test "t_managed_hook_release_records_name_the_releases_of_a_token":
    let records = recordsOf(
      "v0.2.0 " & tok("pre-push", a1),
      "v0.2.10 " & tok("pre-push", a1),
      "v0.2.9 " & tok("pre-push", a1),
      "v0.2.11 " & tok("pre-push", a2))
    let known = knownOlderReleases(records)
    check describeReleaseSpan(known[tok("pre-push", a1)]) ==
      "reprobuild v0.2.0 through v0.2.10"
    check describeReleaseSpan(known[tok("pre-push", a2)]) ==
      "reprobuild v0.2.11"
    check newestReleaseContracts(records)["pre-push"] == tok("pre-push", a2)

  test "t_managed_hook_release_records_committed_file_satisfies_the_rules":
    let path = currentSourcePath().parentDir.parentDir.parentDir / "libs" /
      "repro_cli_support" / "src" / "repro_cli_support" /
      "managed_hook_release_contracts.txt"
    let parsed = parseReleaseContractRecords(readFile(path))
    checkpoint(parsed.errors.join("\n"))
    check parsed.errors.len == 0
    check releaseContractRecordViolations(parsed.records).len == 0
    # Every release from v0.2.0 on is recorded with the same five hooks; the
    # rebuild against each tag is `managed_hook_release_records.sh check`.
    var hooksOf = initTable[string, seq[string]]()
    for r in parsed.records:
      hooksOf.mgetOrPut(r.release, @[]).add(r.hook)
    check "v0.2.0" in hooksOf
    for release, hooks in hooksOf:
      checkpoint(release & ": " & hooks.join(", "))
      check hooks.len == 5
