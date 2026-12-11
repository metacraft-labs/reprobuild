## The system state directory and the files in it are private to the account
## that owns them, whatever the umask.
##
## A system profile can carry the bytes of files the host keeps with
## restricted modes (`fs.systemFile` with mode `0640`), and an apply embeds
## the profile text in each generation's envelope; its audit log can carry
## the output tail of a failed action. The state directory was created by
## plain `createDir` (0755 under umask 022) and its files by `writeFile`
## (0644), wider than the files the profile copies.

import std/[os, tempfiles, unittest]
when defined(posix):
  import std/posix

import repro_test_support/reasoned_skip
import repro_infra/[apply_lock, audit_log, gen_envelope, plan_envelope,
  state_dir]

const NoModeBits = "a Windows file has no mode bits; who may read the " &
  "state is the state directory's DACL"

when defined(posix):
  proc modeOf(path: string): int =
    var st: Stat
    doAssert lstat(path.cstring, st) == 0, "lstat " & path
    int(st.st_mode) and 0o7777

  template withUmask(mask: int; body: untyped) =
    let saved = umask(Mode(mask))
    try:
      body
    finally:
      discard umask(saved)

suite "system state is private to the account that owns it":
  test "a new state directory and its layout are created 0700 whatever the umask":
    when defined(windows):
      skip(NoModeBits)
    else:
      let root = createTempDir("t-private-state-", "")
      defer: removeDir(root)
      let state = root / "var" / "lib" / "repro" / "system"
      withUmask(0o002):
        ensureSystemStateDir(state)
      for dir in [state, generationsRoot(state), plansRoot(state),
                  locksDir(state)]:
        check modeOf(dir) == 0o700

  test "a state directory an earlier repro left 0755 is narrowed to 0700":
    when defined(windows):
      skip(NoModeBits)
    else:
      let root = createTempDir("t-private-state-", "")
      defer: removeDir(root)
      let state = root / "system"
      createDir(state)
      check chmod(state.cstring, Mode(0o755)) == 0
      createDir(generationsRoot(state))
      check chmod(generationsRoot(state).cstring, Mode(0o755)) == 0
      ensureSystemStateDir(state)
      check modeOf(state) == 0o700
      check modeOf(generationsRoot(state)) == 0o700

  test "a shared directory with the sticky bit is refused, and left as it is":
    when defined(windows):
      skip(NoModeBits)
    else:
      let root = createTempDir("t-private-state-", "")
      defer: removeDir(root)
      let shared = root / "shared"
      createDir(shared)
      check chmod(shared.cstring, Mode(0o1777)) == 0
      expect OSError:
        ensureSystemStateDir(shared)
      check modeOf(shared) == 0o1777
      check not dirExists(generationsRoot(shared))

  test "envelopes, plans, the apply lock and the audit log are written 0600 whatever the umask":
    when defined(windows):
      skip(NoModeBits)
    else:
      let root = createTempDir("t-private-state-", "")
      defer: removeDir(root)
      let state = root / "system"
      const gid = "0123456789abcdef0123456789abcdef"
      withUmask(0o002):
        ensureSystemStateDir(state)
        writeGenerationEnvelope(pointerPath(state, gid), GenerationEnvelope(
          schemaVersion: GenSchemaVersion, generationId: gid,
          activationTimestamp: 1_700_000_000, hostIdentity: "h",
          planId: "p", profileDigestHex: "d",
          profileText: "fs.systemFile \"/etc/app.key\" {\n  content = " &
            "\"not for other accounts\"\n  mode = \"0640\"\n}\n"))
        writePlanFile(planPath(state, "p"), PlanEnvelope(planId: "p",
          createdTimestamp: 1_700_000_000, hostIdentity: "h",
          profileDigestHex: "d"))
        check acquireApplyLock(state)
        appendAuditRecord(applyLogPath(state, gid), AuditRecord(
          timestamp: 1_700_000_000, operationKind: "inlineExecCall",
          resourceAddress: "a", outcome: "failed",
          diagnostic: "tail: output of a failed action"))
      check modeOf(generationDir(state, gid)) == 0o700
      check modeOf(pointerPath(state, gid)) == 0o600
      check modeOf(planPath(state, "p")) == 0o600
      check modeOf(applyLockPath(state)) == 0o600
      check modeOf(generationLogDir(state, gid)) == 0o700
      check modeOf(applyLogPath(state, gid)) == 0o600
      # The control: each reads back as before.
      check readGenerationEnvelope(pointerPath(state, gid)).generationId == gid
      check readPlanFile(planPath(state, "p")).hostIdentity == "h"
      check readApplyLockRecord(state).pid == getCurrentProcessId()
      check readAuditLog(applyLogPath(state, gid)).records.len == 1
      releaseApplyLock(state)
