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
## case of the first suite but the positive controls goes red.
##
## A second suite pins §11.2 step 3's hold for accounts (an adopt changes
## only the resource it names; the hold once covered files only, so a later
## adopt converged an account an earlier one claimed): a plan-only ``runAddonApply`` adopt of one account, with
## the other account of the current generation owned by the ledger and
## other than declared (an earlier adoption), decides the held one ``no-op``
## and leaves ``update`` out of the ledger diff -- for a ``passwd.user`` held
## across the adopt of a group and for a ``passwd.group`` held across the
## adopt of a user. Its negative control plans the same generation without
## the adopt and gets the ``update``, so the fixture is an owned account
## that differs. Falsifying mutation:
## ``-d:reproAddonMutation=adopt-converges-held-accounts`` (the account
## loop does not hold): both hold cases go red, the controls stay green.
##
## The VM gate ``e2e_addon_adopt_refuses_the_drift_flags`` runs the same
## refusal, and the hold, on a host against a real account, group and file.
##
## *Mocking.* None: the generated parser, the apply entry point and the
## host's own account database (``root``, which every host has). The plan
## writes nothing; its dpkg database is an empty fixture.

import std/[options, os, strutils, tempfiles, unittest]

import repro_infra
import repro_addon/addon_apply
import repro_addon/base_identity
import repro_addon/cli
import repro_addon/collision
import repro_addon/ledger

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

const
  # The host's root account and group, declared other than they are: no
  # shell is this one, and no host gives root the gid 4242.
  RootUser = "passwd.user {\n  name = \"root\"\n  shell = " &
    "\"/nonexistent/a18-not-a-shell\"\n}\n"
  RootGroup = "passwd.group {\n  name = \"root\"\n  gid = \"4242\"\n}\n"

proc planOver(storedProfile: string; owned: openArray[string];
              givenProfile: string; adopt: seq[string]): AddonApplyResult =
  ## A plan-only apply of ``givenProfile`` (an adopt of ``adopt``, or an
  ## ordinary apply when it is empty) over a current generation whose stored
  ## operator profile is ``storedProfile`` and whose ledger owns each
  ## account of ``owned`` (``user:<n>`` / ``group:<n>``) at its state now,
  ## as an earlier adopt records it. Nothing is written to the host.
  let root = createTempDir("a18-hold-", "")
  defer: removeDir(root)
  let state = root / "system"
  createDir(state / "addon")
  writeFile(state / "addon" / "own.profile", "")
  writeFile(state / "addon" / "user.profile", storedProfile)
  var led = Ledger(generation: "g1")
  for key in owned:
    let kind = key.split(':')[0]
    let now = accountFingerprintValue(kind, key.split(':')[1])
    doAssert now.len > 0, "the host has no " & key
    led.entries.add(LedgerEntry(class: lcAccount, path: key, value: now,
      kindHint: kind, resource: key))
  writeLedger(state / "addon-ledger", led)
  createDir(root / "dpkg" / "var/lib/dpkg/info")
  writeFile(root / "dpkg" / "var/lib/dpkg/status", "")
  let d = newDpkgDriver(root / "dpkg",
    proc(u: string): UnitProvision {.gcsafe.} =
      UnitProvision(loadState: "not-found"))
  runAddonApply(AddonApplyOptions(stateDir: state, hostIdentity: "adopt-tb",
    userProfileText: givenProfile, adoptAddresses: adopt,
    planOnly: true, driver: d,
    # The build host is not a matrix base; the plan is over a fixture.
    baseIdentity: some(BaseIdentity(id: "debian", versionId: "13",
                                    architecture: "amd64"))))

proc verdictOf(r: AddonApplyResult; address: string): string =
  for c in r.collisions:
    if c.address == address: return c.verdict
  "(no collision line)"

proc reasonOf(r: AddonApplyResult; address: string): string =
  for c in r.collisions:
    if c.address == address: return c.reason
  ""

proc diffNames(r: AddonApplyResult; verb, address: string): bool =
  ## Whether the ledger diff has a ``verb`` line for ``address``.
  for line in r.ledgerDiff:
    let f = line.split('\t')
    if f.len >= 3 and f[0] == verb and f[2] == address: return true
  false

suite "an adopt holds an account an earlier adopt claimed (§11.2 step 3)":
  test "negative control: without the adopt, the owned accounts update":
    # The fixture is what the hold is for: each account is the ledger's
    # and other than declared, so an ordinary apply converges it.
    let r = planOver(RootUser & RootGroup, ["user:root", "group:root"],
                     RootUser & RootGroup, @[])
    check verdictOf(r, "user:root") == $cvUpdate
    check verdictOf(r, "group:root") == $cvUpdate
    check diffNames(r, $cvUpdate, "user:root")
    check diffNames(r, $cvUpdate, "group:root")

  test "a passwd.user the ledger owns is held across an adopt of a group":
    let r = planOver(RootUser, ["user:root"], RootUser & RootGroup,
                     @["group:root"])
    check verdictOf(r, "group:root") == $cvAdopt     # positive control
    check diffNames(r, $cvAdopt, "group:root")
    check verdictOf(r, "user:root") == $cvNoOp
    check "held at its current state" in reasonOf(r, "user:root")
    check not diffNames(r, $cvUpdate, "user:root")

  test "a passwd.group the ledger owns is held across an adopt of a user":
    let r = planOver(RootGroup, ["group:root"], RootUser & RootGroup,
                     @["user:root"])
    check verdictOf(r, "user:root") == $cvAdopt      # positive control
    check diffNames(r, $cvAdopt, "user:root")
    check verdictOf(r, "group:root") == $cvNoOp
    check "held at its current state" in reasonOf(r, "group:root")
    check not diffNames(r, $cvUpdate, "group:root")
