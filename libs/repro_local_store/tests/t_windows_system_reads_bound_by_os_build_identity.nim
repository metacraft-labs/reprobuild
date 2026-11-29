## Verification entry `t_windows_system_reads_bound_by_os_build_identity`
## (Edge-Derived-Identities.md §3.2 item 2, owner decision C1): on Windows
## a record carries no observed path under `%SystemRoot%`, and its portable
## weak fingerprint carries the OS build identity tuple instead. A missing
## field makes the record non-portable.
##
## rq-memcap-mac's review of this leg (relayed 2026-11-29): in the engine,
## `%SystemRoot%` is today a blanket UNTRACKED logical root, and
## `classify()` drops every read under an untracked root outright -- with
## no identity in the record's key at all. That is the bug the spec
## forbids: either the identity is complete and the read is elided because
## it is BOUND through the identity instead, or the read must make the
## record non-portable, naming the field. "Dropped, and still portable,
## with nothing bound" is never a legal third outcome.
##
## The platform-neutral hook that enforces this (`computePortableFingerprint`
## and the engine taking a `HostSystemIdentity` plus a
## `HostSystemPathClassifier`, replacing the blanket untracked-root drop for
## the paths the classifier covers) has not landed yet, so this file cannot
## exercise the real engine. What it proves instead is the DECISION RULE the
## hook must implement, against this leg's real reader and classifier:
## `systemReadRefusal` below is that rule, written once here so the
## assertions are about the rule's actual behaviour, not a restatement of
## it; once the hook lands, the Windows leg's job is to pass `identity` and
## `windowsSystemPathCovered` into it and delete this local copy.
##
## Falsifier: dropping UBR from the tuple leaves the case that changes only
## UBR unmoved, and the case below that relies on it (a missing UBR must
## refuse a `%SystemRoot%` read) turns red.

import std/[options, os, strutils, unittest]

import repro_local_store/host_system_identity
import repro_local_store/host_system_identity_windows

proc systemReadRefusal(identity: HostSystemIdentity;
                       classifier: HostSystemPathClassifier;
                       path: string): Option[string] =
  ## What the hook must decide for one read of `path`: `none` when the
  ## classifier does not cover it (some other rule names its root, or it is
  ## outside every one); otherwise `none` only when `identity` is complete
  ## (the read is elided, bound through the identity instead), and
  ## `some(diagnostic)` when it is not.
  ##
  ## Checked THIS way around deliberately: `classifier` is asked first, with
  ## the identity exactly as given, incomplete or not. `readWindowsSystemIdentity`
  ## sets `coveredPrefixes` before any registry read and never clears it on
  ## failure, precisely so this call still answers "covered" for a
  ## `%SystemRoot%` path when the identity reading it is incomplete. A rule
  ## that instead special-cased "ask the classifier only when complete"
  ## would let an incomplete identity's reads through uncovered -- the exact
  ## defect rq-memcap-mac's review named.
  if not classifier(identity, path):
    return none(string)
  if not identity.isComplete():
    return some(identity.diagnostic())
  none(string)

let realIdentity = readWindowsSystemIdentity()

suite "windows: system reads are bound by the OS build identity":

  test "the real reader completes on this host":
    checkpoint realIdentity.diagnostic()
    check realIdentity.isComplete()
    check realIdentity.coveredPrefixes.len > 0

  test "a %SystemRoot% read is not refused when the identity is complete":
    # It is ELIDED instead: bound through canonicalText into the weak
    # fingerprint (t_windows_host_system_identity_reader.nim and
    # t_host_system_identity.nim cover that binding), not read byte for
    # byte. This rule's job is only to say the read is not what makes the
    # record non-portable.
    let path = realIdentity.coveredPrefixes[0] / "System32" / "kernel32.dll"
    check realIdentity.isComplete()
    check systemReadRefusal(realIdentity, windowsSystemPathCovered,
      path).isNone()

  test "a path outside %SystemRoot% is not this rule's concern either way":
    var incomplete = realIdentity
    incomplete.fields = @[]
    incomplete.missingField = WinUBR
    incomplete.missingReason = "RegGetValueW failed (2)"
    check systemReadRefusal(realIdentity, windowsSystemPathCovered,
      r"C:\Users\someone\file.txt").isNone()
    check systemReadRefusal(incomplete, windowsSystemPathCovered,
      r"C:\Users\someone\file.txt").isNone()

  test "a missing UBR refuses a %SystemRoot% read, naming UBR (the falsifier)":
    var missingUbr = realIdentity
    missingUbr.fields = @[]
    missingUbr.missingField = WinUBR
    missingUbr.missingReason = "RegGetValueW failed (2)"
    check not missingUbr.isComplete()
    # coveredPrefixes carries over: set before any field read, so the rule
    # still recognises this as a %SystemRoot% path.
    check missingUbr.coveredPrefixes == realIdentity.coveredPrefixes
    let path = realIdentity.coveredPrefixes[0] / "System32" / "kernel32.dll"
    let refusal = systemReadRefusal(missingUbr, windowsSystemPathCovered,
      path)
    check refusal.isSome()
    check WinUBR in refusal.get()

  test "a missing ANY field refuses a %SystemRoot% read":
    for i in 0 ..< realIdentity.fields.len:
      let name = realIdentity.fields[i][0]
      var missing = realIdentity
      missing.fields = @[]
      missing.missingField = name
      missing.missingReason = "RegGetValueW failed (2)"
      let path = realIdentity.coveredPrefixes[0] / "System32" / "x.dll"
      let refusal = systemReadRefusal(missing, windowsSystemPathCovered,
        path)
      check refusal.isSome()
      check name in refusal.get()

  test "an identity that never read SystemRoot still covers nothing, " &
      "safely, not incorrectly \"not a system path\"":
    # A caller that constructs a HostSystemIdentity without going through
    # this leg's reader at all (a test seam elsewhere, say) gets the FAIL-
    # CLOSED answer: nothing is covered, so this rule reports no verdict --
    # correctly leaving the read to whatever OTHER rule applies to an
    # unclassified path, rather than silently asserting it is a system read.
    let blank = HostSystemIdentity(platform: hspWindows)
    check blank.coveredPrefixes.len == 0
    check systemReadRefusal(blank, windowsSystemPathCovered,
      r"C:\Windows\System32\x.dll").isNone()
