## The whole-graph metadata shortcut (`hotMetadataRecordInputsUnchanged`)
## deduplicates inputs that several records share, so each is stat'ed once.
## Its dedupe key must hold every field the per-input comparison compares:
## an input skipped as "already seen" is never compared at all.
##
## THE DEFECT THIS PINS (found by the independent review of ReproOS M17
## deliverables 7/8). `FileMetadata` gained the executable bit
## (Edge-Derived-Identities.md §3.5 rider of 2026-11-29: every policy
## compares it), but the dedupe key covered path, policy, kind, size and
## mtime only. `chmod` moves neither size nor mtime, so of two records that
## state the same file once executable and once not, the second was skipped
## as already seen: the shortcut answered "unchanged" for a record whose
## input now differs, and the graph was reported up to date.
##
## MOCK POLICY: none. A real file and real metadata, through the production
## `fingerprintMetadata` (`observeFile`) and `hotMetadataRecordInputsUnchanged`.

import std/[os, tempfiles, unittest]

import repro_local_store

suite "t_hot_metadata_dedupe_compares_executable_bit":
  when defined(posix):
    test "two records stating the same input with different modes are both checked":
      let dir = createTempDir("repro-hot-exec-", "")
      defer: removeDir(dir)
      let tool = dir / "tool"
      writeFile(tool, "#!/bin/sh\n")
      setFilePermissions(tool, getFilePermissions(tool) + {fpUserExec})
      let asNow = observeFile(tool, ffpTimestamp)
      require asNow.metadata.executable
      var stale = asNow
      stale.metadata.executable = false
      let current = ActionResultRecord(policy: ffpTimestamp, inputs: @[asNow])
      let outdated = ActionResultRecord(policy: ffpTimestamp, inputs: @[stale])
      # Positive control: the record that matches the file is unchanged.
      check hotMetadataRecordInputsUnchanged([current])
      # Alone, the outdated record is changed...
      check not hotMetadataRecordInputsUnchanged([outdated])
      # ...and it must stay changed behind a record that shares the input.
      check not hotMetadataRecordInputsUnchanged([current, outdated])
