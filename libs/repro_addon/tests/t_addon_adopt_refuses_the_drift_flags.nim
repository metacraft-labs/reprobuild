## ``repro system adopt`` refuses ``--reconcile-drift`` and ``--accept-drift``
## (ReproOS Add-On Mode §11.2: adopt writes nothing to the object it claims;
## CLI page ``system/addon.md`` §"``repro system adopt``"; milestone A18).
##
## Three layers, each with its positive control:
##
## - the add-on's command line (the static binary's, and the words the full
##   engine hands it for ``repro system adopt``) refuses either flag as a
##   usage error, exit 2, before any command runs; the same command line
##   without the flag parses;
## - ``runAddonApply`` refuses an adopt that carries ``reconcileDrift``
##   before it reads or writes its state directory;
## - ``decideAccount`` adopts an unowned account that differs from the
##   profile when the apply is an adopt, whatever ``reconcileDrift`` says.
##
## Falsifying mutation: ``-d:reproAddonMutation=adopt-accepts-drift-flags``
## declares the flags on adopt again and lets them reach the apply: every
## case but the positive controls goes red.
##
## The VM gate ``e2e_addon_adopt_refuses_the_drift_flags`` runs the same
## refusal on a host against a real account and file.
##
## *Mocking.* None: the generated parser, the apply entry point and the
## host's own account database (``root``, which every host has).

import std/[os, tempfiles, unittest]

import repro_infra
import repro_addon/addon_apply
import repro_addon/cli
import repro_addon/collision

const
  Address = "user:root"

proc parseAdopt(extra: openArray[string]): int =
  ## The add-on command line's verdict on ``system adopt <address>
  ## --profile <file> <extra>``: -1 when it parsed into a command to run,
  ## otherwise its exit code.
  var conf: ReproAddonCommandLine
  loadAddonCommandLine(@["system", "adopt", Address, "--profile",
                         "/nonexistent/profile"] & @extra, conf)

suite "repro system adopt refuses the drift flags":
  test "the command line refuses --reconcile-drift as a usage error":
    check parseAdopt(["--reconcile-drift"]) == 2

  test "the command line refuses --accept-drift as a usage error":
    check parseAdopt(["--accept-drift"]) == 2

  test "positive control: the same adopt without either flag parses":
    check parseAdopt([]) == -1

  test "positive control: `repro infra apply` still takes both flags":
    var conf: ReproAddonCommandLine
    check loadAddonCommandLine(@["infra", "apply", "--profile",
      "/nonexistent/profile", "--reconcile-drift"], conf) == -1
    check loadAddonCommandLine(@["infra", "apply", "--profile",
      "/nonexistent/profile", "--accept-drift"], conf) == -1

  test "an adopt that carries reconcileDrift is refused before anything is written":
    let root = createTempDir("a18-adopt-", "")
    defer: removeDir(root)
    let stateDir = root / "system"
    expect ValueError:
      discard runAddonApply(AddonApplyOptions(stateDir: stateDir,
        hostIdentity: "adopt-tb", userProfileText: "",
        reconcileDrift: true, adoptAddresses: @[Address]))
    check not dirExists(stateDir)
    check not fileExists(stateDir)

  test "an adopt claims an unowned differing account as it is":
    # root exists on every host; no shell is this one, so the account
    # differs from the declaration and the ledger does not own it.
    let r = SystemResource(kind: srkPasswdUser, address: Address,
      puName: "root", puShell: "/nonexistent/a18-not-a-shell")
    check decideAccount(r, "", ledgerOwns = false, reconcileDrift = true,
                        adopt = true).verdict == cvAdopt
    check decideAccount(r, "", ledgerOwns = false, reconcileDrift = false,
                        adopt = true).verdict == cvAdopt
    # Positive control: an apply that is not an adopt converges it.
    check decideAccount(r, "", ledgerOwns = false, reconcileDrift = true,
                        adopt = false).verdict == cvReconcile
