## Gate ``e2e_omarchy_addon_hook_uninstall`` (milestone AR6; spec
## ReproOS-Add-On-Mode §4.3.2, §6.2, §6.4, §7.7, §12.2; threat model T48,
## T49, G45).
##
## AR1's byte-identity sequence (``e2e_arch_addon_bootstrap_uninstall_byte_identity``)
## on the Omarchy VM, whose generation 0 now carries the post-update hook
## ``~omarchy/.config/omarchy/hooks/post-update.d/90-repro-addon``: the
## fingerprint, with the account's hook tree (``omarchy-hooks``), taken twice
## (determinism); bootstrap, a generation that adds a unit and a file, one
## that removes the unit and changes the file, uninstall -- every diff equal
## to what the ledgers account for, and the fingerprint after uninstall
## equal to the one before bootstrap: uninstall leaves the operator's hook
## directory as preflight saw it. After bootstrap the hook is the add-on's
## script for its binary, root-owned 0644, ``post-update.d`` (created when
## it was missing) the account's; the re-assert unit compares the hook with
## the ledger (``ok``, then ``drift`` naming it once the account replaces
## it), and the next plan reports it (a note: no apply repairs it, so it
## must not fail every later apply).
##
## Negative controls (spec §4.3.2: the no-follow writer and the owner
## checks), each followed by the proof that nothing outside the home was
## written or removed:
##
## - *at preflight*: (a) the account plants a symbolic link at the hook's
##   path, pointing at a path under ``/etc``; (b) the account replaces
##   ``post-update.d`` with a link to a root-owned directory under ``/etc``.
##   Each time the preflight's read-only walk refuses (its ``omarchy-hook``
##   check fails) and so does bootstrap, the link's target is not created
##   or written, and the host's fingerprint is the baseline's but for the
##   account's own link;
## - *at uninstall*: (c) ``post-update.d`` replaced with a link to an
##   ``/etc`` directory holding a decoy with the hook's very bytes; (d) the
##   hook replaced with a link to an ``/etc`` decoy with the same bytes.
##   Each time uninstall leaves the link and the decoy, reports the drift
##   and stays incomplete; once the account's change is undone, the next
##   uninstall completes;
## - *at the write itself*: (a') after the final uninstall, a fresh
##   bootstrap whose preflight passed is held at the seam point
##   ``omarchy-hook-write`` (``seams.nim``; this gate runs the seam build),
##   just before ``writeOmarchyHook``; the account plants (a)'s link then.
##   The writer itself refuses (``linkat`` never replaces a name), the
##   link's target is not created, and the link is left. The bootstrap has
##   done its first steps by then, so this is the gate's last control and
##   its guest is discarded.
##
## Falsifying mutations (``REPRO_ADDON_MUTATION``), one per routine, each
## turning exactly its own control red:
## ``omarchy-hook-preflight-skips-walk`` -- the preflight passes (a)'s link
## (the gate stops at (a): the bootstrap after it is not this run's
## subject); ``omarchy-hook-writer-follows-links`` -- (a') writes the link's
## target; ``omarchy-hook-remover-follows-links`` -- uninstall (c) removes
## through the replaced directory (and (d), the final uninstall and the
## final comparison may be red after it).
##
## Bases: the Omarchy VM (``omarchy-amd64``).
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1`` (``just e2e_omarchy_addon_hook_uninstall``).
##
## *Mocking.* None: the Omarchy VM Omarchy's installer laid out, real
## systemd, the real static add-on binary; the account's actions are run as
## the account (``runuser``).

import std/[json, os, strutils, unittest]

import repro_test_support/reasoned_skip
import repro_addon/[fingerprint, generation0, seams]

import ./arch_gate_support
import ./arch_update_support

const
  Gate = "e2e_omarchy_addon_hook_uninstall"
  Target = "/etc/repro-gate-hook-target"
  TargetDir = "/etc/repro-gate-hook-dir"
  ControlA = "bootstrap (a): a link at the hook's path is refused by the preflight; nothing outside the home is written"
  ControlB = "bootstrap (b): post-update.d replaced with a link is refused by the preflight; nothing outside the home is written"
  ControlC = "uninstall (c): post-update.d replaced with a link: nothing removed through it, drift, incomplete"
  ControlD = "uninstall (d): the hook replaced with a link: the link and its target left, drift, incomplete"
  CreatedDir = "bootstrap created post-update.d (absent before): the account's, 0755 under umask 077, in the ledger"
  ControlAPrime = "bootstrap (a'): a link planted after the preflight is refused by the writer; its target is not created"
  UninstallDone = "uninstall completes once the account's changes are undone"
  FinalIdentity = "base fingerprint after uninstall == before bootstrap (the hook directory as preflight saw it)"

proc expectedFalsifier(mut: string; b: BaseImage): Falsifier =
  let early = @["baseline: udevadm settle and systemctl daemon-reload",
                "fingerprint is deterministic",
                "the fingerprint has omarchy-hooks records (the real hook tree)"]
  let mid = early & @[ControlA, ControlB,
    "after the bootstrap controls the host is the baseline again",
    "preflight is compatible", "bootstrap",
    "bootstrap diff == generation 0 ledger (the hook included)",
    "the hook is the add-on's script for its binary, root-owned 0644",
    CreatedDir,
    "apply generation 1", "apply generation 2"]
  case mut
  of "omarchy-hook-preflight-skips-walk":
    Falsifier(required: @[ControlA], mustRunGreen: early)
  of "omarchy-hook-writer-follows-links":
    Falsifier(required: @[ControlAPrime],
      mustRunGreen: mid & @[ControlC, ControlD, UninstallDone, FinalIdentity])
  of "omarchy-hook-remover-follows-links":
    Falsifier(required: @[ControlC],
      mayBeRed: @[ControlD, UninstallDone, FinalIdentity, ControlAPrime],
      mustRunGreen: mid)
  else: raise unknownMutation(Gate, mut)

proc runBase(b: BaseImage; record: JsonNode): seq[string] =
  var g: Guest
  let steps = newJArray()
  var fails: seq[string]
  proc step(name: string; ok: bool; detail: string) =
    steps.add(%*{"step": name, "ok": ok, "detail": detail})
    if not ok: fails.add(b.name & ": " & name & ": " & detail)
  try:
    g = newArchGuest(b)
    g.boot()
    g.prepareArchGuest()
    let (repro, sha) = g.installArtefact()
    record["artefactSha256"] = %sha
    let account = accountFor(b)
    let home = g.run("getent passwd " & account & " | cut -d: -f6").strip()
    let hooks = home & "/.config/omarchy/hooks"
    let dir = hooks & "/post-update.d"
    let hook = omarchyHookPath(home)
    proc asAccount(cmd: string): ExecOut =
      g.exec("runuser -u " & account & " -- sh -c " & quoteShell(cmd))
    # The guest's Omarchy ships `post-update.d`; it is moved aside before
    # the baseline, so bootstrap must create it -- the writer's creation
    # path (mkdirat, the checks on the new directory, the descriptor chown
    # and chmod) -- on the guest's btrfs home, under an operator umask of
    # 077 (below).
    record["postUpdateDirShipped"] = %(g.exec("test -d " & dir).exitCode == 0)
    discard asAccount("test -d " & dir & " && mv " & dir & " " & hooks &
                      "/post-update.d.shipped; true")
    let dirExisted = g.exec("test -d " & dir & " -a ! -L " & dir).exitCode == 0
    record["postUpdateDirBefore"] = %dirExisted
    record["hookTreeBefore"] = %g.exec("ls -la " & hooks & " " & dir & " 2>&1").stdout

    g.settleBaseline(step)
    let f0 = g.fingerprintArch(repro, account)
    sleep(20_000)
    let f0b = g.fingerprintArch(repro, account)
    let det = identityReport(f0, f0b)
    step("fingerprint is deterministic", det.ok, det.text)
    if not det.ok: return fails
    step("the fingerprint has omarchy-hooks records (the real hook tree)",
         hooksRecorded(f0), g.run("ls -la " & hooks & " 2>&1"))
    let flags = g.firstProfileFlag(b)
    let anchors = g.installAnchors()

    proc refusedBootstrap(): tuple[refused: bool; said: string] =
      let pre = g.preflightArch(repro, anchors.flags & flags)
      let boot = g.exec(repro & " system addon bootstrap --plan " &
        planDigestOf(pre.stdout) & anchors.flags & flags, timeoutSec = 1800)
      # Refused by the preflight's own read-only walk (its `omarchy-hook`
      # check), not only somewhere later in bootstrap.
      (pre.exitCode != 0 and "omarchy-hook" in (pre.stdout & pre.stderr) and
         boot.exitCode != 0 and g.exec("test -e /var/lib/repro/system/addon/" &
         "addon-ledger").exitCode != 0,
       "preflight exit " & $pre.exitCode & "\n" & pre.stdout & pre.stderr &
         "\nbootstrap exit " & $boot.exitCode & "\n" & boot.stdout & boot.stderr)

    # (a) A link at the hook's path.
    block:
      if not dirExisted: discard asAccount("mkdir " & dir)
      discard asAccount("ln -s " & Target & " " & hook)
      let r = refusedBootstrap()
      let wrote = g.exec("test -e " & Target & " -o -L " & Target).exitCode == 0
      let fa = g.fingerprintArch(repro, account)
      var allowed = @["omarchy-hooks:" & hook]
      if not dirExisted: allowed.add("omarchy-hooks:" & dir)
      let same = identityReport(f0, fa, allowed)
      step(ControlA, r.refused and not wrote and same.ok and
             symlinkTargetIs(g, hook, Target),
           r.said & "\n" & Target & (if wrote: " was written" else: " absent") &
             "\n" & same.text)
      if not (r.refused and not wrote and same.ok):
        # A mutated preflight let bootstrap go ahead: nothing after this
        # measures anything.
        return fails
      discard g.exec("rm -f " & hook)
      if not dirExisted: discard g.exec("rmdir " & dir)
    # (b) post-update.d replaced with a link to a root directory under /etc.
    block:
      discard g.exec("mkdir -m 0755 " & TargetDir)
      if dirExisted: discard asAccount("mv " & dir & " " & dir & ".gate-aside")
      discard asAccount("ln -s " & TargetDir & " " & dir)
      let r = refusedBootstrap()
      let wrote = g.run("ls -A " & TargetDir).strip().len > 0
      step(ControlB, r.refused and not wrote,
           r.said & "\n" & TargetDir & ": " & g.run("ls -la " & TargetDir))
      if not (r.refused and not wrote): return fails
      discard g.exec("rm -f " & dir)
      if dirExisted: discard asAccount("mv " & dir & ".gate-aside " & dir)
      discard g.exec("rmdir " & TargetDir)
    let fc = g.fingerprintArch(repro, account)
    let back = identityReport(f0, fc)
    step("after the bootstrap controls the host is the baseline again",
         back.ok, back.text)

    # The real bootstrap.
    # Under the operator's umask of 077: the created directory must still be
    # 0755 (the ledger records it so; Omarchy's own hook installer adds
    # hooks there).
    if not g.bootstrapArch("umask 077; " & repro, step, flags).ok: return fails
    let exe = g.gen0ReproExe()
    let l0 = g.ledgerOf()
    let f1 = g.fingerprintArch(repro, account)
    let d0 = deltaReport(f0, f1, "", l0)
    step("bootstrap diff == generation 0 ledger (the hook included)",
         d0.ok and ("omarchy-hooks\t" & hook) in f1, d0.text)
    let st = g.run("stat -c '%u:%g %a %F' " & hook).strip()
    step("the hook is the add-on's script for its binary, root-owned 0644",
         st == "0:0 644 regular file" and
           g.sha256InGuest(hook) == sha256Hex(omarchyHookScript(exe)) and
           ("omarchyHook\t" & hook) in l0,
         st & "\n" & g.run("head -12 " & hook))
    let dst = g.run("stat -c '%U %a %F' " & dir).strip()
    step(CreatedDir,
         not dirExisted and dst == account & " 755 directory" and
           ("omarchyHook\t" & dir) in l0,
         dst & "\n" & l0)
    let ra = g.exec("systemctl restart repro-addon-reassert.service; " &
      "cat /var/lib/repro/system/addon/reassert-report", timeoutSec = 600)
    step("the re-assert unit compares the hook with the ledger: ok",
         ra.stdout.contains(": ok"), ra.stdout & ra.stderr)

    let a1 = g.applyProfile(repro, "gen1", gen1Profile(exe, account))
    step("apply generation 1", a1.exitCode == 0, a1.stdout & a1.stderr)
    if a1.exitCode != 0: return fails
    let l1 = g.ledgerOf()
    let f2 = g.fingerprintArch(repro, account)
    let d1 = deltaReport(f1, f2, l0, l1)
    step("generation 1 diff == ledger delta", d1.ok, d1.text)
    let a2 = g.applyProfile(repro, "gen2", gen2Profile(account))
    step("apply generation 2", a2.exitCode == 0, a2.stdout & a2.stderr)
    if a2.exitCode != 0: return fails
    let l2 = g.ledgerOf()
    let f3 = g.fingerprintArch(repro, account)
    let d2 = deltaReport(f2, f3, l1, l2)
    step("generation 2 diff == ledger delta", d2.ok, d2.text)

    # The account replaces the hook: drift, at boot and in the next plan.
    let original = g.run("base64 -w0 " & hook).strip()
    discard asAccount("rm -f " & hook & " && echo 'echo mine' > " & hook)
    let rd = g.exec("systemctl restart repro-addon-reassert.service; " &
      "cat /var/lib/repro/system/addon/reassert-report", timeoutSec = 600)
    step("a hook the account replaced: the re-assert unit reports drift naming it",
         rd.stdout.contains("drift") and hook in rd.stdout, rd.stdout & rd.stderr)
    let pd = g.planProfile(repro, "gen2", gen2Profile(account))
    step("a hook the account replaced: the next plan reports it",
         ("the Omarchy post-update hook " & hook) in pd.stdout,
         "exit " & $pd.exitCode & "\n" & pd.stdout & pd.stderr)
    discard g.exec("rm -f " & hook & " && printf '%s' " & original &
      " | base64 -d > " & hook & " && chown 0:0 " & hook & " && chmod 0644 " & hook)
    step("put back, the hook is the ledger's again",
         g.exec(repro & " system addon verify").exitCode == 0,
         g.exec(repro & " system addon verify").stdout)

    # (c) post-update.d replaced with a link at uninstall.
    let fBeforeUninstall = g.fingerprintArch(repro, account)
    block:
      discard g.exec("mkdir -m 0755 " & TargetDir & " && printf '%s' " &
        original & " | base64 -d > " & TargetDir & "/90-repro-addon")
      discard asAccount("mv " & dir & " " & dir & ".gate-aside && ln -s " &
        TargetDir & " " & dir)
      let un = g.exec(repro & " system addon uninstall", timeoutSec = 1800)
      let said = un.stdout & un.stderr
      step(ControlC,
           un.exitCode != 0 and g.exec("test -f " & TargetDir &
             "/90-repro-addon").exitCode == 0 and
             g.exec("test -L " & dir).exitCode == 0 and "symbolic link" in said and
             g.exec("test -d /var/lib/repro/system/addon").exitCode == 0,
           "exit " & $un.exitCode & "\n" & said)
      discard g.exec("rm -f " & dir)
      discard asAccount("mv " & dir & ".gate-aside " & dir)
      discard g.exec("rm -rf " & TargetDir)
    # (d) The hook replaced with a link to a decoy with its bytes.
    block:
      discard g.exec("printf '%s' " & original & " | base64 -d > " & Target)
      discard asAccount("rm -f " & hook & " && ln -s " & Target & " " & hook)
      let un = g.exec(repro & " system addon uninstall", timeoutSec = 1800)
      let said = un.stdout & un.stderr
      step(ControlD,
           un.exitCode != 0 and g.exec("test -f " & Target).exitCode == 0 and
             symlinkTargetIs(g, hook, Target) and "symbolic link" in said,
           "exit " & $un.exitCode & "\n" & said)
      discard g.exec("rm -f " & hook & " " & Target)
    let un = g.exec(repro & " system addon uninstall", timeoutSec = 1800)
    step(UninstallDone,
         un.exitCode == 0, un.stdout & un.stderr)
    let f4 = g.fingerprintArch(repro, account)
    let ident = identityReport(f0, f4)
    step(FinalIdentity, ident.ok, ident.text)

    # (a') The writer's own refusal: a bootstrap whose preflight passed,
    # held just before the write while the account plants (a)'s link. Last:
    # the held bootstrap has done its first steps, and the guest goes.
    block:
      discard g.exec("rm -f " & hook & " " & Target)
      if not dirExisted: discard asAccount("mkdir -p " & dir)
      let pre = g.preflightArch(repro, anchors.flags & flags)
      let seam = BootstrapSeamDir
      discard g.run("mkdir -p " & seam & " && echo omarchy-hook-write > " &
        seam & "/test-pause-at")
      discard g.run("setsid sh -c " & quoteShell(repro &
        " system addon bootstrap --plan " & planDigestOf(pre.stdout) &
        anchors.flags & flags & " > /root/boot-a2.log 2>&1; echo $? > " &
        "/root/boot-a2.exit") & " < /dev/null > /dev/null 2>&1 &")
      let held = g.exec("for i in $(seq 1 1800); do test -e " & seam &
        "/test-paused-at && exit 0; test -e /root/boot-a2.exit && exit 1; " &
        "sleep 1; done; exit 1", timeoutSec = 1900).exitCode == 0
      if held: discard asAccount("ln -s " & Target & " " & hook)
      discard g.run("touch " & seam & "/test-resume")
      let ended = g.exec("for i in $(seq 1 1800); do test -e /root/boot-a2.exit " &
        "&& exit 0; sleep 1; done; exit 1", timeoutSec = 1900).exitCode == 0
      let code = g.run("cat /root/boot-a2.exit 2>/dev/null").strip()
      let said = g.run("cat /root/boot-a2.log 2>/dev/null")
      let wrote = g.exec("test -e " & Target).exitCode == 0
      step(ControlAPrime,
           pre.exitCode == 0 and held and ended and code.len > 0 and code != "0" and
             "already exists" in said and not wrote and
             symlinkTargetIs(g, hook, Target),
           "preflight exit " & $pre.exitCode & ", held " & $held & ", ended " &
             $ended & ", bootstrap exit " & code & "\n" & said & "\n" & Target &
             (if wrote: " was written" else: " absent"))
    for (n, t) in [("f0", f0), ("f1", f1), ("f2", f2), ("f3", f3),
                   ("fBeforeUninstall", fBeforeUninstall), ("f4", f4),
                   ("l0", l0), ("l1", l1), ("l2", l2)]:
      writeFile(g.runDir / (n & ".txt"), t)
  except CatchableError as e:
    fails.add(b.name & ": " & e.msg)
    steps.add(%*{"step": "exception", "ok": false, "detail": e.msg})
  finally:
    record["steps"] = steps
    if g != nil:
      record["guest"] = %g.name
      record["log"] = %g.log
      g.destroy()
  fails

suite Gate:
  test "the Omarchy post-update hook is written and removed without following links":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    else:
      var failures: seq[string]
      for b in selectedArchBases():
        if not isOmarchyBase(b):
          failures.add(b.name & ": " & Gate & " runs on the Omarchy VM")
          continue
        let record = archGateRecord(Gate)
        record["base"] = %b.name
        let f = runBase(b, record)
        record["verdict"] = %(if f.len == 0: "green" else: "red")
        let judged = judgeRun(Gate, record, f, expectedFalsifier, b)
        echo "record: ", writeRecord(Gate, record)
        failures.add(judged)
      for f in failures: echo "FAIL ", f
      check failures.len == 0
