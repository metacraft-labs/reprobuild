## The typed diagnostics of ReproOS add-on mode, defined in ONE place.
##
## Add-on mode lets Reprobuild manage a declared set of systemd units, `/etc`
## files, system accounts, tmpfiles/sysctl fragments and secrets on top of a
## distribution-managed host (Debian, Ubuntu, ...). Every refusal it makes is
## typed, so a script, a test and the operator see the same name for the
## same reason. The full set is listed here even where the code that raises a
## code lives in another module, so a second definition of a name cannot
## appear: modules that refuse something in add-on mode import this one and
## raise through `newAddOnError` (or one of the subtypes below).
##
## Each message starts with the diagnostic's name (`EAddOnModeMismatch: ...`)
## so it survives every layer that flattens an exception into text.

type
  AddOnDiagnostic* = enum
    ## The add-on diagnostics. The string value is the name every message
    ## starts with.
    adOutOfScope = "EAddOnOutOfScope"
      ## A resource kind, field or path outside what the add-on may manage,
      ## or a machine-only field (kernel, bootloader, disks, base
      ## networking).
    adPackageOwned = "EAddOnPackageOwned"
      ## A target path is owned by an installed distribution package.
    adUnitShadows = "EAddOnUnitShadows"
      ## A unit name is already provided by a distribution package.
    adUnsupportedBase = "EAddOnUnsupportedBase"
      ## The host's base is outside the supported matrix.
    adModeMismatch = "EAddOnModeMismatch"
      ## The host registry says `addOn` and the host is not a distribution
      ## host, or the host is a distribution host the registry declares
      ## without saying how its system is managed.
    adExclusiveOverlap = "EAddOnExclusiveOverlap"
      ## An `exclusive` unit could not be confirmed stopped before its
      ## successor starts.
    adBaseLayerOwned = "EAddOnBaseLayerOwned"
      ## A path, prefix or unit intersects what a configuration layer above
      ## the distribution writes.
    adStoreChanged = "EAddOnStoreChanged"
      ## A store path the generation runs from changed between the
      ## switch's realise step and its flip (spec §10.2).
    adFloorNotEffective = "EAddOnFloorNotEffective"
      ## A floored unit's effective configuration, as systemd reads it
      ## after the switch's daemon-reload, does not hold the floor it was
      ## rendered under (spec §10.1): nothing was started.
    adNetworkGuard = "EAddOnNetworkGuard"
      ## The network guard (spec §4.5): a `network` generation failed one of
      ## the guard's invariants, or its timer fired, and was reverted
      ## (recorded `rolled-back`); or, before the switch, an address another
      ## LAN device holds answered the duplicate-address probe, or what the
      ## guard checks is not on the host.
    adCollision = "EAddOnCollision"
      ## A refusal of the collision decision table (spec §4.3) that has no
      ## more specific diagnostic: a symbolic link on the target path, a
      ## diversion by someone else, a diversion opt-in on a base without
      ## diversions, a `linux.sysctl` key a later base fragment overrides,
      ## a resource at a kept pre-bootstrap input's path (spec §6.1); and
      ## the observation the table decides on failing (an incomplete dpkg
      ## database, a unit `systemctl show` cannot report).
      ## Raised as ``collision.AddonCollisionError``.
    adContained = "EAddOnContained"
      ## The host is contained (an evidence detector fired): an apply the
      ## deploy agent drives is refused until an operator releases it.
    adManagementPath = "EAddOnManagementPath"
      ## A deploy-agent apply would write, divert or replace something that
      ## can cut the management path: sshd, the login PAM stacks, the
      ## firewall or network classes (spec §7.5, §4.5).
    adCompiledProfile = "EAddOnCompiledProfile"
      ## A compiled profile the signed manifest does not vouch for (the
      ## compiled-profile pin, spec §7.5).
    adEgressObserverUnavailable = "EAddOnEgressObserverUnavailable"
      ## The base cannot host the egress observer: no `nft`, or a kernel
      ## without the nftables features it needs. Bootstrap has no fallback.
    adGuardTimer = "EAddOnGuardTimer"
      ## Arming a network-guard timer failed (`systemd-run` refused, or the
      ## guard's static `repro` copy is missing and the store is unreadable;
      ## spec §4.5 step 4, §13 decisions 125-128). Before a switch the apply
      ## refuses; during a revert it is reported and the revert goes on.
    adHostBooting = "EAddOnHostBooting"
      ## A switch that would record a loaded base unit's state for the
      ## first time was refused because the host is still booting
      ## (`systemctl is-system-running` reports `initializing` or
      ## `starting`): a unit still starting would be recorded as not
      ## running, and a later hand-back would stop it. `--accept-booting`
      ## applies anyway, recording a unit that is starting or has a queued
      ## start job as running (spec §7.1; §13 decision 201).
    adSwitchPending = "EAddOnSwitchPending"
      ## Uninstall refused because a switch's pending marker exists (spec
      ## §6.4 step 0, §8.4): finish the switch or run `repro system addon
      ## recover` first. Nothing was changed.
    adSnapshotLeft = "EAddOnSnapshotLeft"
      ## A `repro-addon` snapper snapshot could not be deleted: by a revert
      ## (which still records `rolled-back`), the orphan sweep, retention,
      ## or uninstall (which then stays incomplete). Names the snapshot and
      ## the error (spec §7.2, §8.4; §13 decision 119).
    adRootSnapshot = "EAddOnRootSnapshot"
      ## `rootSnapshot = "required"` and no snapper configuration covers
      ## `/`, or `snapper create` failed: the apply is refused before
      ## anything is written (spec §7.2, §8.5).

  EAddOn* = object of CatchableError
    ## Base of every add-on refusal.
    diagnostic*: AddOnDiagnostic

  EAddOnOutOfScope* = object of EAddOn
    ## `adOutOfScope`: names what was refused and who declared it.
    field*: string
      ## The refused configuration field: a resource kind
      ## (`linux.nixosSystemModule`), a resource field
      ## (`linux.firewallRule.chain`), or a machine-configuration field
      ## (`bootloader`).
    activity*: string
      ## The activity that set it; "" when it is profile-wide.
    subject*: string
      ## The resource or entry that carries the field, as diagnostics name
      ## it (`linux.firewallRule `ssh``), or "".

  EAddOnModeMismatch* = object of EAddOn
    ## `adModeMismatch`.
    host*: string
      ## The host the registry was asked about.
    declaredMode*: string
      ## What the registry says (`addOn`, or `full` for an entry without a
      ## `system:` key).
    observedBase*: string
      ## The base the host was observed to run (`os-release` `ID`, or a
      ## description when there is none).

  EAddOnUnsupportedBase* = object of EAddOn
    ## `adUnsupportedBase`.
    observedBase*: string

proc diagnosticMessage*(diagnostic: AddOnDiagnostic; detail: string): string =
  ## `"<name>: <detail>"`, the shape every add-on message has.
  $diagnostic & ": " & detail

proc newAddOnError*(diagnostic: AddOnDiagnostic; detail: string):
    ref EAddOn =
  ## A plain `EAddOn` for a diagnostic that carries no structured fields.
  result = newException(EAddOn, diagnosticMessage(diagnostic, detail))
  result.diagnostic = diagnostic

proc newAddOnOutOfScope*(field, activity, subject, detail: string):
    ref EAddOnOutOfScope =
  ## `EAddOnOutOfScope` naming `field` and the activity that set it (spec
  ## ReproOS-Add-On-Mode §8.3); `detail` says why it is out of scope.
  let who =
    if activity.len > 0: "activity `" & activity & "`"
    else: "the profile (no activity)"
  result = newException(EAddOnOutOfScope, diagnosticMessage(adOutOfScope,
    "field `" & field & "`" &
    (if subject.len > 0: " of " & subject else: "") &
    ", set by " & who & ", is out of scope in add-on mode: " & detail))
  result.diagnostic = adOutOfScope
  result.field = field
  result.activity = activity
  result.subject = subject

proc newAddOnModeMismatch*(host, declaredMode, observedBase, detail: string):
    ref EAddOnModeMismatch =
  ## `EAddOnModeMismatch` for `host`.
  result = newException(EAddOnModeMismatch, diagnosticMessage(adModeMismatch,
    detail))
  result.diagnostic = adModeMismatch
  result.host = host
  result.declaredMode = declaredMode
  result.observedBase = observedBase

type
  EAddOnExclusiveOverlap* = object of EAddOn
    ## An `exclusive` unit could not be confirmed stopped before its
    ## successor starts (ReproOS Add-On Mode §7.3): the apply is refused
    ## before the switch flips anything, so the old instance keeps running
    ## alone and the successor is never started.
    unit*: string

proc newAddOnExclusiveOverlap*(unit, detail: string):
    ref EAddOnExclusiveOverlap =
  result = newException(EAddOnExclusiveOverlap,
    diagnosticMessage(adExclusiveOverlap, "unit " & unit &
      " could not be confirmed stopped: " & detail &
      "; the successor is not started and nothing was switched"))
  result.unit = unit

proc newAddOnUnsupportedBase*(observedBase, detail: string):
    ref EAddOnUnsupportedBase =
  ## `EAddOnUnsupportedBase` for a base no add-on realisation covers.
  result = newException(EAddOnUnsupportedBase,
    diagnosticMessage(adUnsupportedBase, detail))
  result.diagnostic = adUnsupportedBase
  result.observedBase = observedBase

# ---------------------------------------------------------------------------
# The collision diagnostics (spec ReproOS-Add-On-Mode §4.3). They are raised
# by the add-on's collision observer at plan time and again before each
# write; the structured fields let the plan's collision report and the
# tests name the package, the path and the alternative the operator has.
# ---------------------------------------------------------------------------

type
  EAddOnPackageOwned* = object of EAddOn
    ## `adPackageOwned`: a target path an installed package lists.
    path*: string
    package*: string
    conffile*: bool
      ## True when the package declares the path a conffile: the case
      ## where editing in place would meet dpkg's conffile prompt on the
      ## next upgrade, so `collision = divert` is the only safe opt-in.
    dropInHint*: string
      ## A drop-in or `.d` directory the program is known to read, when
      ## the observer knows one; "" otherwise.

  EAddOnUnitShadows* = object of EAddOn
    ## `adUnitShadows`: a unit name a package already provides.
    unit*: string
    fragmentPath*: string
      ## The package's unit file (`systemctl show -p FragmentPath`).

proc newAddOnPackageOwned*(path, package: string; conffile: bool;
                           dropInHint: string): ref EAddOnPackageOwned =
  ## `EAddOnPackageOwned` for `path`, owned by `package`. The message names
  ## the opt-ins the decision table allows, drop-in first when one is
  ## known.
  var detail = path & " is " &
    (if conffile: "a conffile" else: "a file") & " of package " & package &
    "; the add-on refuses to write over a package's file"
  if dropInHint.len > 0:
    detail.add(". Prefer a drop-in under " & dropInHint)
    detail.add(", or declare `collision = \"divert\"` on the resource")
  else:
    detail.add(". Declare `collision = \"divert\"` on the resource to " &
      "divert the package's copy to " & path & ".distrib")
  result = newException(EAddOnPackageOwned,
    diagnosticMessage(adPackageOwned, detail))
  result.diagnostic = adPackageOwned
  result.path = path
  result.package = package
  result.conffile = conffile
  result.dropInHint = dropInHint

proc newAddOnPackageOwnedOnArch*(path, package, dropInHint,
                                 why: string): ref EAddOnPackageOwned =
  ## `EAddOnPackageOwned` on a pacman base (ReproOS-Add-On-Mode §4.3.1):
  ## `path` belongs to `package` and `why` says which row refused it -- a
  ## file that is not a backup file (no opt-in), a backup file without
  ## `collision = "takeOver"`, or a backup file pacman reports
  ## `[modified]` or `[missing]`. Unlike the Debian message it never offers
  ## `collision = "divert"`: pacman has no diversions.
  var detail = path & " is a file of package " & package & ": " & why
  if dropInHint.len > 0:
    detail.add(". Prefer a drop-in under " & dropInHint)
  result = newException(EAddOnPackageOwned,
    diagnosticMessage(adPackageOwned, detail))
  result.diagnostic = adPackageOwned
  result.path = path
  result.package = package
  result.conffile = false
  result.dropInHint = dropInHint

proc newAddOnTakeOverRestoreRefused*(path, package, recordedMd5, pacnewMd5,
                                     backupMd5: string): ref EAddOnPackageOwned =
  ## `EAddOnPackageOwned` for the removal or uninstall of a `takeOver`
  ## whose recorded bytes and `<path>.pacnew` both differ from the MD5
  ## pacman's `%BACKUP%` now holds (ReproOS-Add-On-Mode §4.3.1, §13
  ## decision 89): naming the package, the path and the three digests.
  ## Restoring either would leave a file pacman treats as a local edit, so
  ## nothing is restored and the operator resolves it.
  result = newException(EAddOnPackageOwned, diagnosticMessage(adPackageOwned,
    "cannot hand " & path & " back to package " & package & ": the bytes " &
    "the add-on recorded when it took the file over (MD5 " & recordedMd5 &
    ") and " & path & ".pacnew (" &
    (if pacnewMd5.len > 0: "MD5 " & pacnewMd5 else: "absent") &
    ") both differ from the MD5 pacman's %BACKUP% now holds for it (" &
    backupMd5 & "); nothing was restored. Put the packaged version at " &
    path & ".pacnew (or reinstall " & package & "), then remove the " &
    "resource again"))
  result.diagnostic = adPackageOwned
  result.path = path
  result.package = package

proc newAddOnUnitShadows*(unit, fragmentPath: string): ref EAddOnUnitShadows =
  ## `EAddOnUnitShadows` for `unit`, provided by a package at
  ## `fragmentPath`.
  result = newException(EAddOnUnitShadows, diagnosticMessage(adUnitShadows,
    unit & " is provided by a package (" & fragmentPath & "); an /etc " &
    "unit of the same name would shadow it. Declare " &
    "`collision = \"dropIn\"` to change the unit without hiding it, or " &
    "`collision = \"replace\"` to shadow it knowingly"))
  result.diagnostic = adUnitShadows
  result.unit = unit
  result.fragmentPath = fragmentPath
