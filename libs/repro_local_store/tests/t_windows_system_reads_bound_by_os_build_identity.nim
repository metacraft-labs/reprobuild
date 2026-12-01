## Verification entry `t_windows_system_reads_bound_by_os_build_identity`
## (Edge-Derived-Identities.md §3.2 item 2, owner decision C1): on Windows a
## record carries no observed path under `%SystemRoot%`; its portable weak
## fingerprint carries the OS build identity tuple in its place. A missing
## field makes the record non-portable, naming it. These cases check that
## binding end to end through `computePortableFingerprint`, with the real
## reader and the real classifier -- mirroring
## `t_macos_system_reads_bound_by_os_build_identity.nim`.
##
## MOCK POLICY: `readWindowsSystemIdentity()` reads this host for real; the
## "a missing field" and "each field moves the fingerprint" cases start from
## that real identity and mutate one field of the VALUE (never the reader),
## which is the test seam `HostSystemIdentity`/`HostSystemPathClassifier`
## document: the callers of a reader, not the reader itself, choose what to
## feed `computePortableFingerprint`.
##
## Falsifier: dropping UBR from the tuple leaves the "missing UBR" case
## below unrefused (it would stay portable, with the read silently left
## out) and turns it red.
##
## The reader and classifier exist only on Windows, so on every other host
## this file compiles to one suite that skips, naming why.

import std/[exitprocs, os, sequtils, strutils, unittest]

import repro_local_store/portable_fingerprint
import repro_local_store/host_system_identity_windows
import repro_test_support/reasoned_skip

when defined(windows):
  let realIdentity = readWindowsSystemIdentity()

  suite "windows: system reads are bound by the OS build identity":

    checkpoint realIdentity.diagnostic()
    doAssert realIdentity.isComplete(),
      "this host's own identity must be complete for the rest of this " &
      "suite to mean anything: " & realIdentity.diagnostic()

    let project = getTempDir() / ("t-windows-binding-" &
      $getCurrentProcessId())
    createDir(project)
    writeFile(project / "main.c", "int main(void) { return 0; }\n")
    addExitProc(proc() = removeDir(project))
    let roots = @[LogicalRoot(label: "project", path: project,
      kind: lrkTracked)]
    const argv = ["cl.exe", "/c", "main.c"]
    const SystemReads = [r"C:\Windows\System32\kernel32.dll",
      r"C:\Windows\System32\ntdll.dll", r"C:\Windows\win.ini",
      r"C:\Windows\System32\drivers\etc\hosts"]

    proc record(identity: HostSystemIdentity;
                reads: openArray[string]): PortableFingerprint =
      var all = @[project / "main.c"]
      all.add(reads)
      computePortableFingerprint(roots, argv, project, [], [], all, [], [],
        hostIdentity = identity, hostClassifier = windowsSystemPathCovered)

    proc weakOf(identity: HostSystemIdentity): string =
      record(identity, SystemReads).weakHex

    test "(1) %SystemRoot% reads leave the record, the tuple enters instead":
      let fp = record(realIdentity, SystemReads)
      checkpoint fp.reason
      check fp.portable
      check fp.strongHex.len > 0
      # The only observed input is the project's own file.
      check fp.inputs.mapIt(it.path) == @["project:main.c"]
      let description = portableKeyDescription(roots, argv, project, [], [],
        [], hostIdentity = realIdentity)
      check portableWeakFingerprint(description) == fp.weakHex
      let bound = description.staticFields.filterIt(
        it.startsWith(IdentityDomain))
      check bound.len == 1
      if bound.len == 1:
        let lines = bound[0].splitLines()
        check ("platform=" & $hspWindows) in lines
        for (name, value) in realIdentity.fields:
          check (name & "=" & value) in lines
      # Without an identity the same reads are outside every logical root.
      let bare = computePortableFingerprint(roots, argv, project, [], [],
        @[project / "main.c", SystemReads[0]], [], [])
      check not bare.portable
      check SystemReads[0] in bare.reason
      check bare.weakHex != fp.weakHex

    test "(2) each field alone moves the weak fingerprint":
      let baseline = weakOf(realIdentity)
      var seen = @[baseline]
      for i in 0 ..< realIdentity.fields.len:
        var moved = realIdentity
        let (name, value) = moved.fields[i]
        moved.fields[i] = (name, value & "-changed")
        checkpoint name
        check moved.isComplete()
        check moved.canonicalText() != realIdentity.canonicalText()
        let weak = weakOf(moved)
        check weak notin seen
        seen.add(weak)
        check record(moved, SystemReads).portable

    test "(3) a missing field refuses every %SystemRoot% read, naming it":
      for i in 0 ..< realIdentity.fields.len:
        let name = realIdentity.fields[i][0]
        var missing = realIdentity
        missing.fields = @[]
        missing.missingField = name
        missing.missingReason = "RegGetValueW failed (2)"
        check not missing.isComplete()
        for read in SystemReads:
          let fp = record(missing, [read])
          checkpoint name & ": " & read
          check not fp.portable
          check name in fp.reason
        # A record with no %SystemRoot% read is unaffected.
        check record(missing, []).portable

    test "(4) a missing UBR specifically refuses (the falsifier)":
      var missingUbr = realIdentity
      missingUbr.fields = @[]
      missingUbr.missingField = WinUBR
      missingUbr.missingReason = "RegGetValueW failed (2)"
      let fp = record(missingUbr, [SystemReads[0]])
      check not fp.portable
      check WinUBR in fp.reason

    test "(5) a path outside %SystemRoot% is unaffected by the identity":
      check record(realIdentity, [project / "main.c"]).portable
      var missing = realIdentity
      missing.fields = @[]
      missing.missingField = WinUBR
      missing.missingReason = "RegGetValueW failed (2)"
      # No %SystemRoot% read at all: a missing field names nothing to
      # refuse.
      check record(missing, []).portable

else:
  suite "windows: system reads are bound by the OS build identity":
    test "the Windows build identity exists only on Windows":
      echo "[platform N/A] no Windows registry or %SystemRoot% off Windows"
      skip("platform N/A: no Windows registry or %SystemRoot% off Windows")
