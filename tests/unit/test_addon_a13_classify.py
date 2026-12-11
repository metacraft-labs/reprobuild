"""The A13 verdict classifier judges a record by the cell it was run for.

WHAT IS UNDER TEST
==================

``scripts/addon_a13_classify.py``: ``classify(cell, record)`` decides whether
an A13 add-on VM gate cell's record is what the cell must show. It is the
verdict behind every "as expected" cell of the A13 measurement records.
reprobuild-pm issue
``2026-11-14-addon-a13-classifier-accepts-another-gates-record-and-an-empty-green-one``
found that it compared only the verdict and, for some kinds, the red step:

* a green record with no steps was "as expected" for every green kind
  without its own evidence branch (adopt, confirm, floorupgrade, ...);
* a conversion-gate record of debian-12 was "as expected" for
  ``adopt-ubuntu-24.04`` and for any ``conv-<base>``: the record's ``gate``
  and ``base`` were never read;
* an adopt record with its every-switch and live-cross-check steps and
  fields deleted was still green "as expected";
* a red single-target cell was "as expected" for any record red at the
  target step, whatever add-on build, gate-level mutation or engine build
  produced it (the engine's build was not in the record at all).

These cases pin each of those, and the fixes' own edges: the base's
architecture suffix, a record that names an engine closure whose build is
unknown, a green record with a red or ``exception`` step, the seam builds,
a gate that reads ``REPRO_A13_MUTATION`` but whose record does not say what
it was, and the parser for ``nix derivation show`` in both its output
shapes. Positive controls -- a well-formed record of every green kind and of
a sample of red kinds -- are accepted, so no rejection here can come from a
classifier that rejects everything.

FIXTURES, JUSTIFIED
===================

The records are synthetic, built in this file. The real gate records (in
``build/addon-gates/records``) carry workstation paths, guest logs of
several megabytes and the run's store paths, and this repository is public,
so none is committed. Each synthetic record has the fields and steps the
gate writes (names taken from the gates' sources and from the round-7 green
records at 757b04f116), filler steps to reach the gate's step count, and
nothing else. No mock replaces the classifier: its module is imported and
its CLI runs as a subprocess. The engine-build resolver's ``nix`` calls are
replaced by canned ``nix derivation show`` output, because a unit test must
not depend on a particular store path existing on the host; the parser is
the code under test there, and the real resolution is exercised by
re-classifying the round-7 records (reprobuild-pm Measurements).
"""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "addon_a13_classify.py"


def load_classifier():
    spec = importlib.util.spec_from_file_location("addon_a13_classify", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


cls = load_classifier()

ADOPT = "e2e_addon_adopt_hand_configured_service"
CONV = "e2e_addon_to_reproos_conversion_keeps_state"
TICK = "e2e_addon_tick_observes_a_fresh_cycle"
HARDRESET = "e2e_addon_hard_reset_at_every_step"
HELD = "e2e_addon_floor_held_until_checked"
HELD_D151 = ("decision 151, add-on switch: after the switch the socket "
             "and the path unit are active, an instance runs on a "
             "connection, and the path's service ran")
HELD_D151_WINDOW = ("decision 151, add-on switch: while the switch holds "
                    "their units, the socket and the path unit are stopped "
                    "(no connection accepted under a burst, no start of the "
                    "path's service while its path exists)")
ENGINE = "/nix/store/00000000000000000000000000000000-reprobuild-test"

ADOPT_EVERY_SWITCH_STEPS = [
    "switch 1 of the updated profile succeeds and keeps the edit",
    "switch 2 of the updated profile succeeds and keeps the edit",
    "the add-on switch refuses a unit systemd loaded unconfined, and it "
    "never starts (held through the revert)",
    "after the generator and the manifest are gone, the switch succeeds",
    "a confined service that depends_on a file is applied and runs "
    "confined, carried state on the host",
    "the operator's reload left systemd's loaded definition running the "
    "service as root (the case's premise)",
    "a switch that changes only a file the service depends_on judges it as "
    "systemd loads it before restarting it: it never runs as root",
    "after the manifest is gone, the switch back to the skeleton succeeds",
    "a switch that changes only a service's credential judges it as systemd "
    "loads it before restarting it: it never runs as root",
    "the credentials-only switch restarted the probe for its credential "
    "alone, and the restarted probe has the value it brought back",
]


def ok(name):
    return {"step": name, "ok": True, "detail": ""}


def red(name, detail=""):
    return {"step": name, "ok": False, "detail": detail}


def padded(named, count, last):
    """``named`` steps, filler up to ``count`` steps, ``last`` at the end."""
    steps = [ok(n) for n in named]
    while len(steps) < count - 1:
        steps.append(ok("filler step %d" % len(steps)))
    steps.append(ok(last))
    return steps


def base_record(gate, base="debian-13", arch="amd64", mutation="",
                gate_mutation="", engine=None, engine_mutation="",
                seams=False, with_gate_mutation=True):
    rec = {"gate": gate, "base": base + "-" + arch, "arch": arch,
           "backend": "qemu", "mutation": mutation}
    if with_gate_mutation:
        rec["gateMutation"] = gate_mutation
    if engine:
        rec["engine"] = engine
        rec["engineBuild"] = {"closure": engine, "mutation": engine_mutation,
                              "testSeams": seams}
    return rec


def conv_probes():
    labels = cls.ROUND4_PROBES + cls.ROUND5_PROBES + cls.ROUND6_PROBES
    probes = {l: {"judged": True, "refusedForReason": True} for l in labels}
    probes["hostControl"] = {"judged": True, "exit": 0, "ran": True}
    return probes


def green(kind, base="debian-13"):
    """A well-formed green record of ``kind``, as its gate writes one."""
    if kind == "adopt":
        rec = base_record(ADOPT, base)
        rec["steps"] = padded(ADOPT_EVERY_SWITCH_STEPS, 48,
                              "after the rollback the state directories are "
                              "unchanged")
        rec["everySwitch"] = {"exit": 0, "restarted": True, "ranAsRoot": False,
                              "loadedUserBefore": "root"}
        rec["liveCrossCheck"] = {"exit": 1, "started": False,
                                 "ranAsRoot": False}
        rec["credentialSwitch"] = {"exit": 0, "restarted": True,
                                   "ranAsRoot": False, "credentialsOnly": True,
                                   "credentialChanged": True,
                                   "tokenReached": True}
        rec["revertStepReached"] = True
        rec["secretPutJudged"] = {
            "a": {"exit": 0, "loadedUserBefore": "root", "refused": False,
                  "restarted": True, "userAfter": "", "ranAsRoot": False,
                  "ok": True},
            "b": {"exit": 1, "refused": True, "restarted": False,
                  "ranAsRoot": False, "ok": True},
            "ok": True}
        rec["steps"].insert(len(ADOPT_EVERY_SWITCH_STEPS), ok(
            "decision 135, add-on host: a profile with a confined template "
            "applies with carried state on the host, and the instances an "
            "enabled target pulls in start confined"))
        rec["decision135AddOn"] = {"exit": 0, "uidA": "61234",
                                   "uidB": "61235", "ran": True,
                                   "judgedTemplate": True,
                                   "refusedTemplate": False}
        rec["decision151Running"] = {"exit": 0, "ok": True}
        rec["decision151Pass"] = {"exit": 0, "ok": True}
        rec["decision151Refused"] = {"exit": 1, "notFailed": True,
                                     "refusedForReason": True}
        rec["decision151Recovered"] = {"exit": 0, "ok": True}
        rec["decision160Revert"] = {"exit": 1, "blocked": "active",
                                    "revertFailed": False,
                                    "dependantRecorded": True,
                                    "dependantInOutput": True, "ok": True}
        rec["decision160Guard"] = {"exit": 1, "after": "a13r10.socket\n",
                                   "ok": True}
        rec["fixingSwitch"] = {"exit": 1, "after": "a13r10.socket\trendered=x\nfailed\n",
                               "ok": True}
        rec["dependantsBlock"] = {"exit": 1, "after": "a13r10-dep.service\tof=a13r10.socket\n",
                                  "ok": True}
        rec["decision160"] = {"recoverExit": 0, "ok": True}
        rec["decision160Done"] = {"exit": 0, "pending": "", "ok": True}
        rec["bootQueuedRestart"] = {"queued": True,
                                    "recordAfterBoot": "a13r10.socket",
                                    "socketAfterBoot": "active",
                                    "recoverExit": 0, "after": "active",
                                    "ok": True}
    elif kind in ("conv", "convseam"):
        rec = base_record(CONV, base, engine=ENGINE,
                          seams=(kind == "convseam"))
        if kind == "conv":
            rec["steps"] = padded([], 68, "a carried unit does not start at "
                                  "boot while its restore fails")
            rec["roundFourProbes"] = conv_probes()
            rec["decision79"] = {"target": {"ran": True},
                                 "socket": {"ran": True}}
            rec["decision135Converted"] = {
                "instances": ["eth-r9-tpl@a.service", "eth-r9-tpl@b.service"],
                "ran": True, "judgedTemplate": True, "judgedByName": False,
                "applyRefusedTemplate": False}
            rec["decision137"] = {
                l: {"ran": True, "triggerActive": "active",
                    "refusedNotLoaded": False} for l in ("socket", "timer")}
            rec["decision137Unheld"] = {
                l: {"ran": True, "triggerActive": "active",
                    "refusedNotLoaded": False, "serviceJudged": False}
                for l in ("socket", "timer")}
            rec["decision137Unheld"]["exit"] = 0
            up = {l: {"triggerActive": True, "ran": True,
                      "trigger": "ActiveState=active Result=success"}
                  for l in ("socket", "path")}
            rec["decision151"] = {"firstApply": up, "nextApply": dict(up),
                                  "running": {"exit": 0, "ok": True}}
            rec["decision153"] = {"exit": 1, "reported": True,
                                  "heldInEtc": True, "started": False,
                                  "judged": True}
            rec["decision153Unjudged"] = {"unit": "a13r12ureq.slice",
                                          "reported": True, "heldInEtc": True,
                                          "active": "inactive",
                                          "targetHeld": False}
            rec["decision153Premise"] = {"startExit": 0, "requirerRan": True,
                                         "heldSkipped": True}
            rec["decisionH1"] = {"staged": "inactive", "active": "active",
                                 "recordLeft": "", "holdLeft": "", "ok": True}
            rec["decisionEssential"] = {"exit": 1, "refused": True,
                                        "dropInWritten": False}
            rec["deadApplyAdopted"] = {"exit": 1, "refusedForReason": True,
                                       "ran": False, "started": False,
                                       "heldInEtc": True, "checkBeganAt": 120.5,
                                       "releasedAt": 160.2,
                                       "serviceActiveAt": -1.0,
                                       "serviceStartedBeforeCheck": False,
                                       "serviceStartedBeforeRelease": False,
                                       "ok": True}
            rec["fullApplyFixing"] = {"staged": "failed", "exit": 0,
                                      "active": "active", "recordLeft": "",
                                      "ok": True}
            rec["deadJudgedActive"] = {"before": "active", "staged": "inactive",
                                       "socketStaged": "inactive",
                                       "exit": 0, "after": "active",
                                       "enabled": "static", "holdLeft": "",
                                       "checkBeganAt": 300.1,
                                       "releasedAt": 305.4,
                                       "serviceActiveAt": 305.6, "ok": True}
            rec["essentialHostTrigger"] = {"exit": 2, "refused": True,
                                           "dropInWritten": False, "held": "",
                                           "ok": True}
            rec["lateEssentialTrigger"] = {"sshdSocketBefore": "not-found",
                                           "activeBefore": "active",
                                           "exit": 1, "named": True,
                                           "held": "", "active": "active",
                                           "ok": True}
            rec["prefixDropInRefused"] = {"exit": 2, "refused": True,
                                          "written": False, "ok": True}
            rec["essentialRequirementRefused"] = {"exit": 2, "refused": True,
                                                  "written": "",
                                                  "connected": "a13-connected",
                                                  "ok": True}
            rec["carriedRetired"] = {"exit": 0, "requirementsAfter": "",
                                     "ok": True}
            rec["orderingCheck"] = "not run: the product engine carries no seam"
        else:
            rec["steps"] = padded([], 37, "a carried unit without default "
                                  "dependencies waits for the restore (held "
                                  "at its seam) and does not start when it "
                                  "fails")
            rec["orderingCheck"] = "run (engine seam build)"
    elif kind == "confirm":
        rec = base_record("e2e_addon_confirm_or_revert", base,
                          with_gate_mutation=False)
        rec["steps"] = padded([], 28, "uninstall")
    elif kind == "floorupgrade":
        rec = base_record("e2e_addon_floor_upgrade_keeps_installed_generations",
                          base, with_gate_mutation=False)
        rec["steps"] = padded([], 24, "and its service serves page-prefloor")
    elif kind == "hardreset":
        rec = base_record(HARDRESET, base, with_gate_mutation=False)
        rec["steps"] = padded(
            ["receipt receipt-before-rename: after the reset the receipt is "
             "the old one",
             "receipt receipt-before-dir-fsync: after the reset the receipt "
             "is the old one or the new one"], 181, "uninstall")
        rec["testSeams"] = True
    elif kind == "refused":
        rec = base_record("e2e_addon_refused_recovery_keeps_its_record", base,
                          with_gate_mutation=False)
        rec["steps"] = padded([], 26, "uninstall")
    elif kind == "tickctl":
        rec = base_record(TICK, base, with_gate_mutation=False)
        rec["variant"] = ""
        rec["steps"] = padded([], 14, "a tick after a reboot, which armed "
                              "the timer, observes only its own cycle")
    elif kind == "agente2e":
        rec = base_record("e2e_addon_agent_end_to_end", base)
        rec["steps"] = padded([], 17, "the sequence floor is 4")
    elif kind == "validator":
        rec = base_record("e2e_addon_validator_never_double_signs", base,
                          engine=ENGINE)
        # Its gateMutation is its own REPRO_A12_MUTATION; tickUnits's
        # REPRO_A13_MUTATION is a13GateMutation.
        rec["a13GateMutation"] = ""
        rec["steps"] = padded([], 32, "positive control: a second database's "
                              "real double sign is found")
    elif kind == "parity":
        rec = base_record("e2e_addon_reproos_service_parity", base,
                          engine=ENGINE)
        rec["steps"] = padded([], 59, "the add-on guest's re-assert "
                              "materialises the token and starts the failed "
                              "vaultwarden again")
    elif kind == "heldwin":
        rec = base_record(HELD, base, with_gate_mutation=False)
        rec["steps"] = padded([], 21, HELD_D151)
        rec["decision151Window"] = {
            "socket": "Result=success NAccepted=3 NRefused=0 ActiveState=inactive",
            "acceptedBefore": "3", "acceptedDuring": "3",
            "path": "Result=success ActiveState=inactive",
            "pathServiceStarts": "0", "ok": True}
        rec["decision151Seam"] = {
            "during": "Result=success NAccepted=3 NRefused=0 ActiveState=inactive",
            "after": "Result=success ActiveState=active",
            "pathAfter": "Result=success ActiveState=active active",
            "startedBefore": "6", "startedAfter": "7", "ok": True}
    else:
        raise KeyError(kind)
    rec["verdict"] = "green"
    return rec


def red_record(kind, base="debian-13"):
    """A well-formed red record of ``kind``, from the build its cell names."""
    if kind == "mutexec":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="exec-first-command-only")
        probes = conv_probes()
        probes["r6exec"] = {"judged": True, "exit": 0, "ran": True}
        rec["roundFourProbes"] = probes
        rec["steps"] = [ok("bootstrap"),
                        red("round 6, exec: refused while the directory is "
                            "pending"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutimport":
        rec = base_record(ADOPT, base, mutation="import-writes-skeleton")
        rec["steps"] = [ok("bootstrap"),
                        red("import wrote nothing (fingerprint identical)")]
    elif kind == "mutstate":
        rec = base_record(ADOPT, base, gate_mutation="converge-touches-state")
        rec["steps"] = [ok("bootstrap"),
                        red("alertmanager's state directory is byte-identical "
                            "across the converge")]
    elif kind == "mutunordered":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="restore-unordered", seams=True)
        rec["steps"] = [ok("bootstrap"),
                        red("a carried unit without default dependencies "
                            "waits for the restore (held at its seam) and "
                            "does not start when it fails")]
    elif kind == "tickarmed":
        rec = base_record(TICK, base, with_gate_mutation=False)
        rec["variant"] = "tick-leaves-timer-armed"
        rec["steps"] = [ok("bootstrap"),
                        red("a tick after a reboot, which armed the timer, "
                            "observes only its own cycle",
                            "timer-cycle-intervened (exit 0, ) seq 8: "
                            "repro-agent-fetch.timer triggered during this "
                            "tick (last trigger 2min 17.5s us monotonic, 0 "
                            "when the tick began)")]
    elif kind == "tickold":
        rec = base_record(TICK, base, with_gate_mutation=False)
        rec["variant"] = "tick-joins-in-flight"
        rec["steps"] = [ok("bootstrap"),
                        red("the tick observes a fresh cycle, which applies "
                            "sequence 3")]
    elif kind in ("mutliveset", "mutcallsite"):
        rec = base_record(ADOPT, base, mutation=(
            "narrowed-live-set" if kind == "mutliveset"
            else "live-check-call-site-reverted"))
        rec["credentialSwitch"] = {"exit": 0, "restarted": True,
                                   "ranAsRoot": True, "credentialsOnly": True,
                                   "credentialChanged": True}
        rec["steps"] = [ok("bootstrap"),
                        red(ADOPT_EVERY_SWITCH_STEPS[8]),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutreceipt":
        rec = base_record(HARDRESET, base, mutation="receipt-no-fsync",
                          with_gate_mutation=False)
        rec["steps"] = [
            ok("receipt receipt-before-rename: after the reset the receipt is "
               "the old one"),
            red("receipt receipt-before-dir-fsync: after the reset the receipt "
                "is the old one or the new one", "on disk (0 bytes)")]
    elif kind in ("mutreissuetgt", "mutreissuesock"):
        rec = base_record(CONV, base, engine=ENGINE, engine_mutation=(
            "reissue-skips-targets" if kind == "mutreissuetgt"
            else "reissue-skips-sockets"))
        mine = "target" if kind == "mutreissuetgt" else "socket"
        other = "socket" if kind == "mutreissuetgt" else "target"
        rec["decision79"] = {mine: {"ran": False}, other: {"ran": True}}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 79, %s: a confined static service an "
                            "enabled %s pulls in is up after the apply" %
                            (mine, mine)),
                        red("stopped at the first red step under the mutation")]
    elif kind == "muttrigconv":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="triggers-left-running")
        hit = {l: {"triggerActive": False, "ran": False,
                   "trigger": "ActiveState=failed Result=trigger-limit-hit"}
               for l in ("socket", "path")}
        rec["decision151"] = {"firstApply": hit}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 151, full apply (first realisation): a "
                            "socket with connections arriving and a path unit "
                            "whose path exists, held through the apply, are "
                            "active after it and their services run")]
    elif kind == "muttrigheld":
        rec = base_record(HELD, base, mutation="triggers-left-running",
                          with_gate_mutation=False)
        # As measured at reprobuild c5237a255d: 130 connections accepted in
        # the window, and the socket up again after the switch.
        rec["decision151Window"] = {
            "socket": "Result=success NAccepted=133 NRefused=172 ActiveState=active",
            "acceptedBefore": "3", "acceptedDuring": "133",
            "path": "Result=success ActiveState=active",
            "pathServiceStarts": "12", "ok": False}
        rec["decision151Seam"] = {
            "during": "Result=success NAccepted=133 NRefused=172 ActiveState=active",
            "after": "Result=success ActiveState=active",
            "pathAfter": "Result=success ActiveState=active active",
            "startedBefore": "3", "startedAfter": "4", "ok": True}
        rec["steps"] = [ok("and the service runs after C"),
                        ok("generation D pauses after the drivers' writes, "
                           "before step 6"),
                        red(HELD_D151_WINDOW),
                        ok("generation D applies once checked"),
                        ok(HELD_D151)]
    elif kind == "mutrevertstarts":
        rec = base_record(ADOPT, base, mutation="revert-starts-unstartable-trigger")
        rec["decision160Revert"] = {"exit": 1, "blocked": "active",
                                    "revertFailed": True, "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 160: a trigger that cannot start again "
                            "fails the switch, and its revert commits with "
                            "the trigger, and the unit that requires it, on "
                            "record"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutfixstart":
        rec = base_record(ADOPT, base, mutation="fixing-switch-skips-starts")
        rec["fixingSwitch"] = {"exit": 0, "after": "inactive\n", "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("the fixing switch: a switch whose generation "
                            "changes the recorded trigger's unit must start "
                            "the trigger, and fails, recorded, when it does "
                            "not start"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutdepblock":
        rec = base_record(ADOPT, base, mutation="dependants-do-not-block")
        rec["dependantsBlock"] = {"exit": 0, "after": "active\n"
                                  "Description=A13 decision-151 probe: generation 4m\n",
                                  "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("dependants block like triggers: a unit on record "
                            "that still does not start refuses a switch that "
                            "leaves it as it is"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutstaleorder":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="live-check-restart-before-stale-holds-cleared")
        rec["decisionH1"] = {"staged": "inactive", "active": "inactive",
                             "recordLeft": "eth-r11-sock.socket", "holdLeft": "",
                             "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("H1: the next full apply clears a dead apply's stale "
                            "hold before it starts the triggers that apply "
                            "left on record, and keeps the record until they "
                            "are up")]
    elif kind == "mutessential":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="essential-requirers-held")
        rec["decisionEssential"] = {"exit": 0, "refused": False,
                                    "dropInWritten": True}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 171: an apply in which an essential "
                            "requirer would be held (a console getty that "
                            "requires a judged unit) is refused before it "
                            "writes anything")]
    elif kind == "mutdeadhold":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="dead-apply-holds-lifted")
        rec["deadApplyAdopted"] = {"exit": 0, "refusedForReason": False,
                                   "ran": True, "started": True,
                                   "heldInEtc": False, "checkBeganAt": 121.0,
                                   "releasedAt": 161.0,
                                   "serviceActiveAt": 118.4,
                                   "serviceStartedBeforeCheck": True,
                                   "serviceStartedBeforeRelease": True,
                                   "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("M3: a judged service a dead full apply held, "
                            "with connections arriving, stays held until the "
                            "next apply's check, and never starts when that "
                            "check refuses it")]
    elif kind == "mutfullfix":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="full-apply-fixing-skips-starts")
        rec["fullApplyFixing"] = {"staged": "failed", "exit": 0,
                                  "active": "inactive", "recordLeft": "",
                                  "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("M2: a full apply whose generation resolves a "
                            "recorded trigger starts it before its commit, "
                            "and clears the record")]
    elif kind == "mutprefixcall":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="dropin-refusal-before-writes-skipped")
        rec["prefixDropInRefused"] = {"exit": 0, "refused": False,
                                      "written": True, "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("round 15: a drop-in on a dashed prefix keeping an "
                            "instance that sets Service= is refused before "
                            "anything is written")]
    elif kind == "mutsecretput":
        rec = base_record(ADOPT, base, mutation="secret-put-unjudged")
        rec["secretPutJudged"] = {
            "a": {"exit": 0, "refused": False, "restarted": True,
                  "ranAsRoot": False, "ok": True},
            "b": {"exit": 0, "refused": False, "restarted": True,
                  "ranAsRoot": False, "ok": False},
            "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 190 (b): with a generator making the "
                            "probe root at the put's own reload, the put "
                            "refuses and the probe never runs as root")]
    elif kind == "mutretire":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="retire-leaves-requirements")
        rec["carriedRetired"] = {"exit": 0, "requirementsAfter":
            "/etc/systemd/system/x.service.d/50-repro-state-restore.conf",
            "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 195: after a successful restore, retire "
                            "removes the marker, every restore requirement "
                            "and the restore unit, and the profile decision "
                            "192 refused applies with sshd still reachable")]
    elif kind == "mutessreq":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="essential-restore-requirement-allowed")
        rec["essentialRequirementRefused"] = {"exit": 0, "refused": False,
            "written": "50-repro-state-restore.conf", "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 192: an apply that would make sshd "
                            "require the carried-state restore is refused "
                            "before it writes anything, and sshd still "
                            "accepts a connection")]
    elif kind == "mutlateess":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="late-essential-report-dropped")
        rec["lateEssentialTrigger"] = {"sshdSocketBefore": "not-found",
                                       "activeBefore": "active",
                                       "exit": 0, "named": False, "held": "",
                                       "active": "active", "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 177(c): an essential trigger systemd "
                            "links to a judged unit only at the apply's reload "
                            "fails the apply, named, and is neither stopped "
                            "nor held")]
    elif kind == "mutdeadactive":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="dead-judged-was-active-lost")
        rec["deadJudgedActive"] = {"before": "active", "staged": "inactive",
                                   "socketStaged": "inactive",
                                   "exit": 0, "after": "inactive",
                                   "enabled": "static", "holdLeft": "",
                                   "checkBeganAt": 300.1, "releasedAt": 305.4,
                                   "serviceActiveAt": -1.0, "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("M-B: a judged service a dead full apply held "
                            "while it ran, not enabled, is started again once "
                            "the next apply's check passes it")]
    elif kind == "mutbootblock":
        rec = base_record(ADOPT, base, mutation="boot-record-starts-block")
        rec["bootQueuedRestart"] = {"queued": False, "recordAfterBoot": "",
                                    "socketAfterBoot": "active",
                                    "recoverExit": 0, "after": "active",
                                    "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("M4: at boot the re-assertion queues the start of "
                            "a recorded trigger without waiting for it and "
                            "leaves the record, which the next recover "
                            "confirms and clears"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutunjudgedreq":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="unjudged-requirers-released")
        rec["decision153"] = {"exit": 1, "reported": True, "heldInEtc": True,
                              "started": False, "judged": True}
        rec["decision153Unjudged"] = {"reported": False, "heldInEtc": False,
                                      "active": "active"}
        rec["decision153Premise"] = {"startExit": 0, "requirerRan": True,
                                     "heldSkipped": True}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 153: a unit the live check does not judge "
                            "that requires a refused unit stays held with it, "
                            "not active, and the apply says why")]
    elif kind == "mutdependants":
        rec = base_record(ADOPT, base, mutation="dependants-started")
        rec["decision160Revert"] = {"exit": 1, "blocked": "active",
                                    "revertFailed": True,
                                    "dependantRecorded": False,
                                    "dependantInOutput": True, "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 160: a trigger that cannot start again "
                            "fails the switch, and its revert commits with "
                            "the trigger, and the unit that requires it, on "
                            "record"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutswitchrecord":
        rec = base_record(ADOPT, base, mutation="switch-ignores-restart-record")
        rec["decision160Guard"] = {"exit": 0, "after": "a13r10.socket\n"
                                   "Description=A13 decision-151 probe: generation 4b\n",
                                   "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        ok("decision 160: a trigger that cannot start again "
                           "fails the switch, and its revert commits with the "
                           "trigger, and the unit that requires it, on record"),
                        red("decision 160: while a trigger is on record, an "
                            "add-on switch that leaves it and its unit as "
                            "they are is refused before it writes anything"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutrestartignored":
        rec = base_record(ADOPT, base, mutation="trigger-restart-failure-ignored")
        rec["decision160Revert"] = {"exit": 0, "blocked": "active",
                                    "pending": "", "ok": False}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 160: a trigger that cannot start again "
                            "fails the switch, and its revert commits with "
                            "the trigger, and the unit that requires it, on "
                            "record"),
                        red("stopped at the first red step under the mutation")]
    elif kind == "mutnoedges":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="trigger-edges-omitted")
        rec["decision137Unheld"] = {
            l: {"ran": False, "triggerActive": "inactive",
                "applyRefused": True, "journalNotLoaded": True,
                "refusedNotLoaded": True, "serviceJudged": False}
            for l in ("socket", "timer")}
        rec["decision137Unheld"]["exit"] = 1
        rec["steps"] = [ok("bootstrap"),
                        ok("decision 137, socket first: a socket declared "
                           "before the service it triggers is applied, "
                           "active, and its service ran"),
                        red("decision 137, unheld socket first: a socket "
                            "declared before the unconfined service it "
                            "triggers, which no hold orders, is applied, "
                            "active, and its service ran"),
                        red("decision 137, unheld timer first: a timer "
                            "declared before the unconfined service it "
                            "triggers, which no hold orders, is applied, "
                            "active, and its service ran")]
    elif kind == "mutholdwin":
        rec = base_record(HELD, base, mutation="start-holds-after-driver-writes",
                          with_gate_mutation=False)
        rec["decision136"] = {"startedBefore": "2", "startedInWindow": "4"}
        rec["steps"] = [
            ok("the floored service did not start in the window (socket, "
               "systemctl start)"),
            ok("generation C's definition is loaded by the drivers' reloads "
               "(the case's premise)"),
            red("decision 136: the hold is loaded before step 6"),
            red("decision 136: the floored service did not start between the "
                "drivers' reloads and step 6 (socket, systemctl start)",
                "2 -> 4")]
    elif kind == "muttplconv":
        rec = base_record(CONV, base, engine=ENGINE,
                          engine_mutation="template-live-by-name")
        rec["roundFourProbes"] = conv_probes()
        rec["decision135Converted"] = {
            "instances": ["eth-r9-tpl@a.service", "eth-r9-tpl@b.service"],
            "ran": False, "judgedTemplate": False, "judgedByName": True,
            "applyRefusedTemplate": True}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 135, converted host: the full apply's "
                            "live check judged the template through its "
                            "observation instance and its instances"),
                        red("decision 135, converted host: a confined "
                            "template's instances an enabled target pulls in "
                            "are up after the full apply")]
    elif kind == "muttpladopt":
        rec = base_record(ADOPT, base, mutation="template-live-by-name")
        rec["decision135AddOn"] = {"exit": 1, "ran": False,
                                   "judgedTemplate": False,
                                   "refusedTemplate": True}
        rec["steps"] = [ok("bootstrap"),
                        red("decision 135, add-on host: the switch's live "
                            "check judged the template through its "
                            "observation instance and its instances"),
                        red("decision 135, add-on host: a profile with a "
                            "confined template applies with carried state on "
                            "the host, and the instances an enabled target "
                            "pulls in start confined")]
    else:
        raise KeyError(kind)
    rec["verdict"] = "red"
    return rec


GREEN_KINDS = ["adopt", "conv", "convseam", "confirm", "floorupgrade",
               "hardreset", "refused", "tickctl", "agente2e", "validator",
               "parity", "heldwin"]
RED_KINDS = ["mutexec", "mutimport", "mutstate", "mutunordered", "tickold",
             "tickarmed",
             "mutreceipt", "mutliveset", "mutcallsite", "muttplconv", "muttpladopt",
             "mutholdwin", "mutnoedges", "mutreissuetgt", "mutreissuesock",
             "muttrigconv", "muttrigheld", "mutrestartignored",
             "mutdependants", "mutswitchrecord", "mutunjudgedreq",
             "mutfixstart", "mutdepblock", "mutstaleorder", "mutessential",
             "mutrevertstarts", "mutdeadhold", "mutfullfix", "mutbootblock",
             "mutdeadactive", "mutlateess", "mutprefixcall", "mutsecretput",
             "mutessreq", "mutretire"]


class Accepts(unittest.TestCase):
    """Positive controls: the classifier is not rejecting everything."""

    def test_every_green_kind(self):
        for kind in GREEN_KINDS:
            with self.subTest(kind=kind):
                self.assertEqual(
                    cls.classify(kind + "-debian-13", green(kind)),
                    (True, kind, "as expected"))

    def test_a_sample_of_red_kinds(self):
        for kind in RED_KINDS:
            with self.subTest(kind=kind):
                self.assertEqual(
                    cls.classify(kind + "-debian-13", red_record(kind)),
                    (True, kind, "as expected"))

    def test_other_bases(self):
        for base in ("debian-12", "ubuntu-24.04"):
            with self.subTest(base=base):
                self.assertTrue(cls.classify("conv-" + base,
                                             green("conv", base))[0])
                self.assertTrue(cls.classify("adopt-" + base,
                                             green("adopt", base))[0])

    def test_a_gate_that_never_reads_the_gate_mutation_may_omit_it(self):
        rec = green("confirm")
        self.assertNotIn("gateMutation", rec)
        self.assertTrue(cls.classify("confirm-debian-13", rec)[0])


class TheIssuesDoctoredInputs(unittest.TestCase):
    """Each input the issue fed the classifier at 757b04f116."""

    def assertRejected(self, cell, rec, *needles):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))
        for n in needles:
            self.assertIn(n, why)

    def test_an_empty_green_record(self):
        for cell in ("adopt-debian-13", "confirm-debian-13",
                     "floorupgrade-debian-13"):
            with self.subTest(cell=cell):
                self.assertRejected(cell, {"verdict": "green", "steps": []})

    def test_a_conversion_record_judged_as_adopt(self):
        self.assertRejected("adopt-ubuntu-24.04", green("conv", "debian-12"),
                            "gate", CONV)

    def test_a_debian_12_record_judged_as_another_base(self):
        self.assertRejected("conv-debian-13", green("conv", "debian-12"),
                            "base", "debian-12-amd64")

    def test_an_adopt_record_without_its_every_switch_case(self):
        rec = green("adopt")
        rec["steps"] = [s for s in rec["steps"]
                        if s["step"] not in ADOPT_EVERY_SWITCH_STEPS]
        del rec["everySwitch"]
        del rec["liveCrossCheck"]
        self.assertRejected("adopt-debian-13", rec)

    def test_an_adopt_record_without_the_every_switch_fields(self):
        for field in ("everySwitch", "liveCrossCheck", "credentialSwitch"):
            with self.subTest(field=field):
                rec = green("adopt")
                del rec[field]
                self.assertRejected("adopt-debian-13", rec, field)

    def test_an_adopt_record_whose_cross_checks_ran_as_root(self):
        for field in ("everySwitch", "liveCrossCheck", "credentialSwitch"):
            with self.subTest(field=field):
                rec = green("adopt")
                rec[field]["ranAsRoot"] = True
                self.assertRejected("adopt-debian-13", rec, field)
        rec = green("adopt")
        rec["liveCrossCheck"]["started"] = True
        self.assertRejected("adopt-debian-13", rec, "liveCrossCheck")

    def test_an_adopt_record_missing_one_every_switch_step(self):
        for name in (ADOPT_EVERY_SWITCH_STEPS[:4] + ADOPT_EVERY_SWITCH_STEPS[6:7]
                     + ADOPT_EVERY_SWITCH_STEPS[8:10]):
            with self.subTest(step=name):
                rec = green("adopt")
                rec["steps"] = [s if s["step"] != name else ok("filler")
                                for s in rec["steps"]]
                self.assertRejected("adopt-debian-13", rec)

    def test_an_adopt_record_whose_credentials_case_was_not_one(self):
        # Case 2e green only for the credentials-only restart it is meant to
        # be (A13 review round 8): one that wrote a unit file, changed no
        # credential, restarted nothing or failed is no evidence.
        for field, value in (("credentialsOnly", False),
                             ("credentialChanged", False),
                             ("restarted", False), ("tokenReached", False),
                             ("exit", 1), ("credentialsOnly", None)):
            with self.subTest(field=field, value=value):
                rec = green("adopt")
                rec["credentialSwitch"][field] = value
                self.assertRejected("adopt-debian-13", rec, "credentialSwitch")

    def test_a_narrowed_live_set_record_not_red_for_its_own_reason(self):
        # The root run must be the credentials-only switch's restart.
        for field in ("ranAsRoot", "restarted", "credentialsOnly",
                      "credentialChanged"):
            with self.subTest(field=field):
                rec = red_record("mutliveset")
                rec["credentialSwitch"][field] = False
                self.assertRejected("mutliveset-debian-13", rec, "own reason")
        rec = red_record("mutliveset")
        rec["steps"] = [ok("bootstrap"),
                        red(ADOPT_EVERY_SWITCH_STEPS[6]),
                        red("stopped at the first red step under the mutation")]
        self.assertRejected("mutliveset-debian-13", rec, "own reason")
        rec = red_record("mutliveset")
        rec["mutation"] = ""
        self.assertRejected("mutliveset-debian-13", rec, "narrowed-live-set")

    def test_a_call_site_record_not_red_for_its_own_reason(self):
        # The call-site falsifier is judged by the same evidence, and under
        # its own build only: the decision-function build is another cell.
        for field in ("ranAsRoot", "restarted", "credentialsOnly",
                      "credentialChanged"):
            with self.subTest(field=field):
                rec = red_record("mutcallsite")
                rec["credentialSwitch"][field] = False
                self.assertRejected("mutcallsite-debian-13", rec, "own reason")
        rec = red_record("mutcallsite")
        rec["mutation"] = "narrowed-live-set"
        self.assertRejected("mutcallsite-debian-13", rec,
                            "live-check-call-site-reverted")

    def test_a_held_window_record_short_of_generation_c(self):
        # Generation C's measured record has 17 steps (reprobuild
        # e9dc503ac9); one that stops before them is not complete.
        rec = green("heldwin")
        rec["steps"] = rec["steps"][:15] + rec["steps"][-1:]
        ok_, _, why = cls.classify("heldwin-debian-13", rec)
        self.assertFalse(ok_, why)

    def test_a_held_window_record_without_generation_d(self):
        # §13 decision 151: generation D's evidence is part of a green
        # record: the socket down in the window, up after the switch.
        for change in ("drop", "notOk", "dropWindow", "accepted", "pathFired"):
            with self.subTest(change=change):
                rec = green("heldwin")
                if change == "drop":
                    del rec["decision151Seam"]
                elif change == "notOk":
                    rec["decision151Seam"]["ok"] = False
                elif change == "dropWindow":
                    del rec["decision151Window"]
                elif change == "accepted":
                    rec["decision151Window"]["acceptedDuring"] = "5"
                else:
                    rec["decision151Window"]["pathServiceStarts"] = "2"
                ok_, _, why = cls.classify("heldwin-debian-13", rec)
                self.assertFalse(ok_, why)


class TheRecordsBuild(unittest.TestCase):
    """A red cell is red under its own build, not another's."""

    def assertRejected(self, cell, rec, *needles):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))
        for n in needles:
            self.assertIn(n, why)

    def test_an_engine_falsifier_under_another_engine(self):
        for engine_mutation in ("", "unit-lines-continue-as-text"):
            with self.subTest(engine=engine_mutation):
                rec = red_record("mutexec")
                rec["engineBuild"]["mutation"] = engine_mutation
                self.assertRejected("mutexec-debian-13", rec,
                                    "engine", "exec-first-command-only")

    def test_an_add_on_falsifier_under_another_add_on_build(self):
        rec = red_record("mutimport")
        rec["mutation"] = "restore-after-start"
        self.assertRejected("mutimport-debian-13", rec, "mutation",
                            "import-writes-skeleton", "restore-after-start")

    def test_a_record_that_does_not_say_its_add_on_build(self):
        rec = red_record("mutimport")
        del rec["mutation"]
        self.assertRejected("mutimport-debian-13", rec, "mutation")

    def test_a_gate_level_falsifier_under_another_gate_mutation(self):
        rec = red_record("mutstate")
        rec["gateMutation"] = ""
        self.assertRejected("mutstate-debian-13", rec, "gateMutation",
                            "converge-touches-state")
        rec = red_record("tickold")
        rec["variant"] = "tick-skips-idle-wait"
        self.assertRejected("tickold-debian-13", rec, "tick-joins-in-flight")

    def test_the_armed_timer_cell_is_red_only_for_the_timer(self):
        # Red at the tick after the reboot, but for another reason (a stale
        # cycle, say) is not the variant caught.
        rec = red_record("tickarmed")
        rec["steps"][-1]["detail"] = "stale-cycle: the fetch joined a cycle"
        self.assertRejected("tickarmed-debian-13", rec)

    def test_a_green_cell_under_a_mutation(self):
        rec = green("tickctl")
        rec["variant"] = "tick-joins-in-flight"
        self.assertRejected("tickctl-debian-13", rec, "tick-joins-in-flight")
        rec = green("adopt")
        rec["mutation"] = "restore-after-start"
        self.assertRejected("adopt-debian-13", rec, "mutation")
        rec = green("conv")
        rec["engineBuild"]["mutation"] = "apply-ignores-carried-state"
        self.assertRejected("conv-debian-13", rec, "engine")

    def test_a_gate_that_reads_the_gate_mutation_must_record_it(self):
        for kind in ("adopt", "agente2e", "validator", "parity", "conv"):
            with self.subTest(kind=kind):
                rec = green(kind)
                del rec["gateMutation"]
                self.assertRejected(kind + "-debian-13", rec, "not recorded")
        rec = green("tickctl")
        del rec["variant"]
        self.assertRejected("tickctl-debian-13", rec, "not recorded")

    def test_the_validator_gates_two_gate_mutations(self):
        # Its gateMutation is REPRO_A12_MUTATION; tickUnits reads
        # REPRO_A13_MUTATION, recorded as a13GateMutation. Both must be
        # recorded, and neither set, for its green cell.
        rec = green("validator")
        del rec["a13GateMutation"]
        self.assertRejected("validator-debian-13", rec, "a13GateMutation",
                            "not recorded")
        rec = green("validator")
        rec["a13GateMutation"] = "tick-joins-in-flight"
        self.assertRejected("validator-debian-13", rec, "tick-joins-in-flight")
        rec = green("validator")
        rec["gateMutation"] = "monitor-sleeps"
        self.assertRejected("validator-debian-13", rec, "gateMutation",
                            "monitor-sleeps")

    def test_an_engine_build_of_another_closure(self):
        rec = red_record("mutexec")
        rec["engineBuild"]["closure"] = ENGINE + "-other"
        self.assertRejected("mutexec-debian-13", rec, "closure")
        rec = red_record("mutexec")
        del rec["engineBuild"]["closure"]
        self.assertRejected("mutexec-debian-13", rec, "closure")

    def test_an_engine_whose_build_is_unknown(self):
        rec = green("conv")
        del rec["engineBuild"]
        self.assertRejected("conv-debian-13", rec, "engineBuild")
        rec = green("conv")
        rec["engineBuild"] = {"closure": ENGINE, "error": "no deriver"}
        self.assertRejected("conv-debian-13", rec, "engineBuild")

    def test_an_engine_cell_whose_record_ran_no_engine(self):
        rec = red_record("mutexec")
        del rec["engine"]
        del rec["engineBuild"]
        self.assertRejected("mutexec-debian-13", rec, "engine")

    def test_the_seam_builds(self):
        rec = green("conv")
        rec["engineBuild"]["testSeams"] = True
        self.assertRejected("conv-debian-13", rec, "testSeams")
        rec = green("convseam")
        rec["engineBuild"]["testSeams"] = False
        self.assertRejected("convseam-debian-13", rec, "testSeams")
        rec = red_record("mutunordered")
        rec["engineBuild"]["testSeams"] = False
        self.assertRejected("mutunordered-debian-13", rec, "testSeams")

    def test_the_base_and_its_architecture(self):
        rec = green("conv")
        rec["base"] = "debian-13-arm64"
        self.assertRejected("conv-debian-13", rec, "base")
        rec = green("conv")
        del rec["base"]
        self.assertRejected("conv-debian-13", rec, "base")


class AGreenRecordIsComplete(unittest.TestCase):

    def assertRejected(self, cell, rec):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))

    def test_a_red_step_in_a_green_record(self):
        for kind in GREEN_KINDS:
            with self.subTest(kind=kind):
                rec = green(kind)
                rec["steps"][3]["ok"] = False
                self.assertRejected(kind + "-debian-13", rec)

    def test_an_exception_step(self):
        for kind in ("conv", "confirm"):
            rec = green(kind)
            rec["steps"].insert(5, {"step": "exception", "ok": True,
                                    "detail": "boom"})
            self.assertRejected(kind + "-debian-13", rec)

    def test_a_truncated_record(self):
        for kind in GREEN_KINDS:
            with self.subTest(kind=kind):
                rec = green(kind)
                rec["steps"] = rec["steps"][:-1]
                self.assertRejected(kind + "-debian-13", rec)

    def test_too_few_steps(self):
        for kind in GREEN_KINDS:
            with self.subTest(kind=kind):
                rec = green(kind)
                rec["steps"] = rec["steps"][-1:]
                self.assertRejected(kind + "-debian-13", rec)


class TheTemplateEvidence(unittest.TestCase):
    """§13 decision 135: the template cases' evidence, green and red."""

    def assertRejected(self, cell, rec):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))

    def test_a_green_record_whose_template_did_not_run(self):
        rec = green("conv")
        rec["decision135Converted"]["ran"] = False
        self.assertRejected("conv-debian-13", rec)
        rec = green("conv")
        del rec["decision135Converted"]
        self.assertRejected("conv-debian-13", rec)
        rec = green("adopt")
        rec["decision135AddOn"]["ran"] = False
        self.assertRejected("adopt-debian-13", rec)
        rec = green("adopt")
        del rec["decision135AddOn"]
        self.assertRejected("adopt-debian-13", rec)
        # Green, instances up, but the live check never judged the template
        # (the round-8 void run): not evidence of decision 135.
        rec = green("adopt")
        rec["decision135AddOn"]["judgedTemplate"] = False
        self.assertRejected("adopt-debian-13", rec)
        rec = green("conv")
        rec["decision135Converted"]["judgedTemplate"] = False
        self.assertRejected("conv-debian-13", rec)
        rec = green("adopt")
        rec["steps"] = [st for st in rec["steps"]
                        if not st["step"].startswith("decision 135")]
        self.assertRejected("adopt-debian-13", rec)

    def test_a_falsifier_red_for_another_reason(self):
        # Red at the template's step, but the template was not refused by
        # name: the mutation did not make it red.
        rec = red_record("muttplconv")
        rec["decision135Converted"]["applyRefusedTemplate"] = False
        self.assertRejected("muttplconv-debian-13", rec)
        rec = red_record("muttplconv")
        rec["decision135Converted"]["judgedByName"] = False
        self.assertRejected("muttplconv-debian-13", rec)
        rec = red_record("muttpladopt")
        rec["decision135AddOn"]["refusedTemplate"] = False
        self.assertRejected("muttpladopt-debian-13", rec)
        # Under another build.
        rec = red_record("muttpladopt")
        rec["mutation"] = ""
        self.assertRejected("muttpladopt-debian-13", rec)
        rec = red_record("muttplconv")
        rec["engineBuild"]["mutation"] = ""
        self.assertRejected("muttplconv-debian-13", rec)


class TheTriggerOrderEvidence(unittest.TestCase):
    """§13 decision 137: both trigger-first cases, green and red."""

    def assertRejected(self, cell, rec):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))

    def test_the_falsifier_reads_the_unheld_triggers(self):
        # A13 review round 9: the decision-151 holds order the R7 triggers,
        # so the falsifier's red must be the unheld (R11) triggers' -- red
        # on R7 alone, or on an R11 service the live check judged (held,
        # so not ordered by the edges alone), is not its red.
        rec = red_record("mutnoedges")
        rec["decision137"] = rec.pop("decision137Unheld")
        self.assertRejected("mutnoedges-debian-13", rec)
        for l in ("socket", "timer"):
            with self.subTest(trigger=l):
                rec = red_record("mutnoedges")
                rec["decision137Unheld"][l]["serviceJudged"] = True
                self.assertRejected("mutnoedges-debian-13", rec)
                rec = red_record("mutnoedges")
                del rec["decision137Unheld"][l]["serviceJudged"]
                self.assertRejected("mutnoedges-debian-13", rec)
                rec = green("conv")
                rec["decision137Unheld"][l]["serviceJudged"] = True
                self.assertRejected("conv-debian-13", rec)
                rec = green("conv")
                rec["decision137Unheld"][l]["ran"] = False
                self.assertRejected("conv-debian-13", rec)
        rec = green("conv")
        del rec["decision137Unheld"]
        self.assertRejected("conv-debian-13", rec)

    def test_a_green_record_whose_trigger_did_not_run(self):
        for l in ("socket", "timer"):
            with self.subTest(trigger=l):
                rec = green("conv")
                rec["decision137"][l]["ran"] = False
                self.assertRejected("conv-debian-13", rec)
                rec = green("conv")
                rec["decision137"][l]["refusedNotLoaded"] = True
                self.assertRejected("conv-debian-13", rec)
        rec = green("conv")
        del rec["decision137"]
        self.assertRejected("conv-debian-13", rec)

    def test_each_half_of_the_refusal_alone_is_not_enough(self):
        # The apply's failure without systemd's "not loaded" reason could be
        # any failure; the journal line without the apply's failure is not
        # this apply's refusal. Both are required, for each trigger.
        for l in ("socket", "timer"):
            for half in ("applyRefused", "journalNotLoaded"):
                with self.subTest(trigger=l, missing=half):
                    rec = red_record("mutnoedges")
                    rec["decision137Unheld"][l][half] = False
                    self.assertRejected("mutnoedges-debian-13", rec)
                    rec = red_record("mutnoedges")
                    del rec["decision137Unheld"][l][half]
                    self.assertRejected("mutnoedges-debian-13", rec)

    def test_a_falsifier_red_on_one_trigger_only(self):
        for l in ("socket", "timer"):
            with self.subTest(trigger=l):
                rec = red_record("mutnoedges")
                rec["decision137Unheld"][l]["refusedNotLoaded"] = False
                self.assertRejected("mutnoedges-debian-13", rec)
                rec = red_record("mutnoedges")
                rec["steps"] = [s for s in rec["steps"] if not
                                s["step"].startswith("decision 137, unheld %s" % l)]
                self.assertRejected("mutnoedges-debian-13", rec)
        rec = red_record("mutnoedges")
        rec["engineBuild"]["mutation"] = ""
        self.assertRejected("mutnoedges-debian-13", rec)


class TheTriggersOfHeldUnits(unittest.TestCase):
    """§13 decisions 151 and 153: their evidence, green and red."""

    def assertRejected(self, cell, rec):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))

    def test_a_green_conversion_whose_trigger_failed(self):
        for apply in ("firstApply", "nextApply"):
            for l in ("socket", "path"):
                with self.subTest(apply=apply, trigger=l):
                    rec = green("conv")
                    rec["decision151"][apply] = dict(rec["decision151"][apply])
                    rec["decision151"][apply][l] = {"triggerActive": False,
                                                    "ran": True}
                    self.assertRejected("conv-debian-13", rec)
        rec = green("conv")
        del rec["decision151"]["nextApply"]
        self.assertRejected("conv-debian-13", rec)
        rec = green("conv")
        rec["decision151"]["running"]["ok"] = False
        self.assertRejected("conv-debian-13", rec)

    def test_a_green_conversion_whose_requirer_ran(self):
        for field, value in (("started", True), ("reported", False),
                             ("heldInEtc", False), ("exit", 0)):
            with self.subTest(field=field):
                rec = green("conv")
                rec["decision153"][field] = value
                self.assertRejected("conv-debian-13", rec)

    def test_a_green_adopt_whose_trigger_failed(self):
        for key, field in (("decision151Running", "ok"),
                           ("decision151Pass", "ok"),
                           ("decision151Refused", "notFailed"),
                           ("decision151Refused", "refusedForReason"),
                           ("decision151Recovered", "ok"),
                           ("decision160Revert", "ok"),
                           ("decision160Guard", "ok"),
                           ("decision160", "ok"), ("decision160Done", "ok")):
            with self.subTest(key=key, field=field):
                rec = green("adopt")
                rec[key][field] = False
                self.assertRejected("adopt-debian-13", rec)
                rec = green("adopt")
                del rec[key]
                self.assertRejected("adopt-debian-13", rec)

    def test_a_trigger_falsifier_red_for_another_reason(self):
        for l in ("socket", "path"):
            with self.subTest(trigger=l):
                rec = red_record("muttrigconv")
                rec["decision151"]["firstApply"][l]["trigger"] = \
                    "ActiveState=inactive Result=success"
                self.assertRejected("muttrigconv-debian-13", rec)
        rec = red_record("mutrevertstarts")
        rec["decision160Revert"]["revertFailed"] = False
        self.assertRejected("mutrevertstarts-debian-13", rec)
        rec = red_record("mutrestartignored")
        rec["decision160Revert"]["exit"] = 1
        self.assertRejected("mutrestartignored-debian-13", rec)
        rec = red_record("mutrestartignored")
        rec["decision160Revert"]["blocked"] = "inactive"
        self.assertRejected("mutrestartignored-debian-13", rec)
        # A13 review round 10: the second shape of trigger-restart-failure-
        # ignored -- the switch goes on and fails on the dependant whose
        # dependency job starts the socket the blocker holds -- and a near
        # miss, another failure with the record empty.
        rec = red_record("mutrestartignored")
        rec["decision160Revert"].update({"exit": 1, "revertFailed": True,
            "dependantJobFailed": True, "socketBindFailed": True})
        ok_, _, why = cls.classify("mutrestartignored-debian-13", rec)
        self.assertTrue(ok_, why)
        for field in ("dependantJobFailed", "socketBindFailed"):
            rec = red_record("mutrestartignored")
            rec["decision160Revert"].update({"exit": 1, "revertFailed": True,
                "dependantJobFailed": True, "socketBindFailed": True})
            rec["decision160Revert"][field] = False
            self.assertRejected("mutrestartignored-debian-13", rec)
        rec = red_record("mutrestartignored")
        rec["decision160Revert"].update({"exit": 1, "pending": "",
            "dependantJobFailed": False, "socketBindFailed": False})
        self.assertRejected("mutrestartignored-debian-13", rec)
        rec = red_record("mutrestartignored")
        rec["decision160Revert"]["pending"] = "a13r10.socket\trendered=x"
        self.assertRejected("mutrestartignored-debian-13", rec)
        rec = red_record("mutrestartignored")
        del rec["decision160Revert"]["pending"]
        self.assertRejected("mutrestartignored-debian-13", rec)
        # A13 review round 11: each new falsifier red for its own reason.
        rec = red_record("mutfixstart")
        rec["fixingSwitch"]["exit"] = 1
        self.assertRejected("mutfixstart-debian-13", rec)
        rec = red_record("mutfixstart")
        rec["fixingSwitch"]["after"] = "a13r10.socket\trendered=x\n"
        self.assertRejected("mutfixstart-debian-13", rec)
        rec = red_record("mutdepblock")
        rec["dependantsBlock"]["after"] = "active\n"
        self.assertRejected("mutdepblock-debian-13", rec)
        rec = red_record("mutstaleorder")
        rec["decisionH1"]["recordLeft"] = ""
        self.assertRejected("mutstaleorder-debian-13", rec)
        rec = red_record("mutstaleorder")
        rec["decisionH1"]["staged"] = "active"
        self.assertRejected("mutstaleorder-debian-13", rec)
        rec = red_record("mutessential")
        rec["decisionEssential"]["dropInWritten"] = False
        self.assertRejected("mutessential-debian-13", rec)
        for key, field, value in (("decisionH1", "ok", False),
                                  ("decisionEssential", "refused", False),
                                  ("decisionEssential", "dropInWritten", True),
                                  ("deadApplyAdopted", "ok", False),
                                  ("decision153Unjudged", "targetHeld", True),
                                  ("deadJudgedActive", "ok", False),
                                  ("lateEssentialTrigger", "ok", False),
                                  ("lateEssentialTrigger", "active", "inactive"),
                                  ("prefixDropInRefused", "ok", False),
                                  ("essentialHostTrigger", "ok", False),
                                  ("fullApplyFixing", "ok", False)):
            rec = green("conv")
            rec[key][field] = value
            self.assertRejected("conv-debian-13", rec)
        # A13 review round 12: each new falsifier red for its own reason.
        # The order decides, not the start: a service that started after
        # the release (what the product does with an adopted unit) is not
        # the falsifier's red, and one never started is not either.
        rec = red_record("mutdeadhold")
        rec["deadApplyAdopted"].update({"serviceActiveAt": 170.0,
                                        "serviceStartedBeforeCheck": False,
                                        "serviceStartedBeforeRelease": False})
        self.assertRejected("mutdeadhold-debian-13", rec)
        rec = red_record("mutdeadhold")
        rec["deadApplyAdopted"].update({"serviceActiveAt": -1.0,
                                        "serviceStartedBeforeRelease": False})
        self.assertRejected("mutdeadhold-debian-13", rec)
        rec = red_record("mutdeadhold")
        rec["deadApplyAdopted"]["checkBeganAt"] = -1.0
        self.assertRejected("mutdeadhold-debian-13", rec)
        # The timestamps decide, not the gate's boolean (round 13, L5): a
        # service that ran after the release is not the falsifier's red
        # even if the boolean says otherwise.
        rec = red_record("mutdeadhold")
        rec["deadApplyAdopted"].update({"serviceActiveAt": 170.0,
                                        "serviceStartedBeforeRelease": True})
        self.assertRejected("mutdeadhold-debian-13", rec)
        # And a product record with the mutation's order is not green.
        rec = green("conv")
        rec["deadApplyAdopted"].update({"serviceActiveAt": 118.4,
                                        "serviceStartedBeforeRelease": True})
        self.assertRejected("conv-debian-13", rec)
        rec = red_record("mutfullfix")
        rec["fullApplyFixing"]["recordLeft"] = "eth-r11-sock.socket"
        self.assertRejected("mutfullfix-debian-13", rec)
        rec = red_record("mutfullfix")
        rec["fullApplyFixing"]["exit"] = 1
        self.assertRejected("mutfullfix-debian-13", rec)
        rec = red_record("mutprefixcall")
        rec["prefixDropInRefused"]["written"] = False
        self.assertRejected("mutprefixcall-debian-13", rec)
        rec = red_record("mutsecretput")
        rec["secretPutJudged"]["b"]["restarted"] = False
        self.assertRejected("mutsecretput-debian-13", rec)
        rec = red_record("mutessreq")
        rec["essentialRequirementRefused"]["exit"] = 1
        self.assertRejected("mutessreq-debian-13", rec)
        rec = red_record("mutretire")
        rec["carriedRetired"]["requirementsAfter"] = ""
        self.assertRejected("mutretire-debian-13", rec)
        rec = red_record("mutlateess")
        rec["lateEssentialTrigger"]["activeBefore"] = "inactive"
        self.assertRejected("mutlateess-debian-13", rec)
        rec = red_record("mutlateess")
        rec["lateEssentialTrigger"]["sshdSocketBefore"] = "loaded"
        self.assertRejected("mutlateess-debian-13", rec)
        rec = red_record("mutlateess")
        rec["lateEssentialTrigger"]["exit"] = 1
        self.assertRejected("mutlateess-debian-13", rec)
        rec = red_record("mutdeadactive")
        rec["deadJudgedActive"]["exit"] = 1
        self.assertRejected("mutdeadactive-debian-13", rec)
        rec = red_record("mutdeadactive")
        rec["deadJudgedActive"]["before"] = "inactive"
        self.assertRejected("mutdeadactive-debian-13", rec)
        # The staging must hold: neither the service nor the socket active.
        rec = red_record("mutdeadactive")
        rec["deadJudgedActive"]["staged"] = "active"
        self.assertRejected("mutdeadactive-debian-13", rec)
        # A product record whose service ran before the release is not green.
        rec = green("conv")
        rec["deadJudgedActive"]["serviceActiveAt"] = 303.0
        self.assertRejected("conv-debian-13", rec)
        rec = red_record("mutbootblock")
        rec["bootQueuedRestart"]["queued"] = True
        self.assertRejected("mutbootblock-debian-13", rec)
        rec = red_record("mutbootblock")
        rec["bootQueuedRestart"]["recordAfterBoot"] = "a13r10.socket"
        self.assertRejected("mutbootblock-debian-13", rec)
        for key in ("fixingSwitch", "dependantsBlock", "bootQueuedRestart"):
            rec = green("adopt")
            rec[key]["ok"] = False
            self.assertRejected("adopt-debian-13", rec)
        # L6: the unjudged-requirer falsifier needs its step's own evidence.
        rec = red_record("mutunjudgedreq")
        rec["decision153Unjudged"] = {"reported": False, "heldInEtc": True,
                                      "active": "inactive"}
        self.assertRejected("mutunjudgedreq-debian-13", rec)
        # §13 decision 153 extended: red because the unjudged requirer was
        # released, with the judged one held and the premise measured.
        rec = red_record("mutunjudgedreq")
        rec["decision153Unjudged"] = {"reported": True, "heldInEtc": True,
                                      "active": "inactive"}
        self.assertRejected("mutunjudgedreq-debian-13", rec)
        rec = red_record("mutunjudgedreq")
        rec["decision153"]["heldInEtc"] = False
        self.assertRejected("mutunjudgedreq-debian-13", rec)
        rec = red_record("mutunjudgedreq")
        rec["decision153Premise"]["requirerRan"] = False
        self.assertRejected("mutunjudgedreq-debian-13", rec)
        for key in ("decision153Unjudged", "decision153Premise"):
            rec = green("conv")
            del rec[key]
            self.assertRejected("conv-debian-13", rec)
        # The owner decision "leave dependants out": red because the revert
        # failed on the dependant it started, not on the trigger.
        rec = red_record("mutdependants")
        rec["decision160Revert"]["dependantRecorded"] = True
        self.assertRejected("mutdependants-debian-13", rec)
        rec = red_record("mutdependants")
        rec["decision160Revert"]["dependantInOutput"] = False
        self.assertRejected("mutdependants-debian-13", rec)
        rec = red_record("mutdependants")
        rec["decision160Revert"]["revertFailed"] = False
        self.assertRejected("mutdependants-debian-13", rec)
        # Finding 1: red because the switch went through with the record
        # pending, not because a marker was pending.
        rec = red_record("mutswitchrecord")
        rec["decision160Guard"]["exit"] = 1
        self.assertRejected("mutswitchrecord-debian-13", rec)
        rec = red_record("mutswitchrecord")
        rec["decision160Guard"]["after"] += "marker\n"
        self.assertRejected("mutswitchrecord-debian-13", rec)
        rec = red_record("mutswitchrecord")
        rec["decision160Guard"]["after"] = ""
        self.assertRejected("mutswitchrecord-debian-13", rec)
        rec = red_record("mutswitchrecord")
        rec["mutation"] = ""
        self.assertRejected("mutswitchrecord-debian-13", rec)
        # §13 decision 151, add-on half: red at the window step because
        # each trigger fired at its held unit, by its own observable, in a
        # switch that paused and applied.
        rec = red_record("muttrigheld")
        rec["decision151Window"]["acceptedDuring"] = "3"   # socket did not fire
        self.assertRejected("muttrigheld-debian-13", rec)
        rec = red_record("muttrigheld")
        rec["decision151Window"]["pathServiceStarts"] = "0"  # path did not fire
        self.assertRejected("muttrigheld-debian-13", rec)
        rec = red_record("muttrigheld")
        rec["decision151Window"]["pathServiceStarts"] = "not a count"
        self.assertRejected("muttrigheld-debian-13", rec)
        rec = red_record("muttrigheld")
        rec["steps"][3]["ok"] = False     # the switch itself failed
        self.assertRejected("muttrigheld-debian-13", rec)
        rec = red_record("muttrigheld")
        rec["steps"][2]["ok"] = True      # green at the window step
        self.assertRejected("muttrigheld-debian-13", rec)
        rec = red_record("muttrigheld")
        del rec["decision151Window"]
        self.assertRejected("muttrigheld-debian-13", rec)
        rec = red_record("muttrigheld")
        rec["mutation"] = ""
        self.assertRejected("muttrigheld-debian-13", rec)


class OwnEvidenceIsRecorded(unittest.TestCase):
    """A13 review round 9: a falsifier's own evidence must be in the record,
    not merely absent from it."""

    def assertRejected(self, cell, rec):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))

    def test_a_reissue_falsifier_without_its_own_half(self):
        for kind, mine in (("mutreissuetgt", "target"),
                           ("mutreissuesock", "socket")):
            with self.subTest(kind=kind):
                rec = red_record(kind)
                del rec["decision79"][mine]
                self.assertRejected(kind + "-debian-13", rec)
                rec = red_record(kind)
                rec["decision79"][mine] = {}
                self.assertRejected(kind + "-debian-13", rec)

    def test_a_held_window_falsifier_without_the_count_before(self):
        rec = red_record("mutholdwin")
        del rec["decision136"]["startedBefore"]
        self.assertRejected("mutholdwin-debian-13", rec)


class TheHoldWindowEvidence(unittest.TestCase):
    """§13 decision 136: the falsifier is red because C's instance ran."""

    def assertRejected(self, cell, rec):
        ok_, _, why = cls.classify(cell, rec)
        self.assertFalse(ok_, "%s accepted: %s" % (cell, why))

    def test_red_for_another_reason(self):
        rec = red_record("mutholdwin")
        rec["decision136"]["startedInWindow"] = "2"
        self.assertRejected("mutholdwin-debian-13", rec)
        rec = red_record("mutholdwin")
        rec["steps"][1]["ok"] = False      # C's definition never loaded
        self.assertRejected("mutholdwin-debian-13", rec)
        rec = red_record("mutholdwin")
        rec["steps"][0]["ok"] = False      # B's window was not held either
        self.assertRejected("mutholdwin-debian-13", rec)
        rec = red_record("mutholdwin")
        rec["mutation"] = "floor-start-unheld"
        self.assertRejected("mutholdwin-debian-13", rec)


class TheEngineBuildResolver(unittest.TestCase):
    """``nix derivation show`` read in both its output shapes."""

    DRV = "/nix/store/11111111111111111111111111111111-reprobuild-test.drv"

    def drv_body(self, out_path, env):
        return {"outputs": {"out": {"path": out_path}}, "env": env}

    def test_the_current_shape(self):
        text = json.dumps({"version": 4, "derivations": {
            Path(self.DRV).name: self.drv_body(
                Path(ENGINE).name,
                {"REPRO_ADDON_MUTATION": "exec-first-command-only"})}})
        b = cls.engine_build_from_derivation(ENGINE, self.DRV, text)
        self.assertEqual(b["mutation"], "exec-first-command-only")
        self.assertIs(b["testSeams"], False)
        self.assertEqual(b["deriver"], self.DRV)

    def test_the_older_flat_shape(self):
        text = json.dumps({self.DRV: self.drv_body(
            ENGINE, {"REPRO_ADDON_TEST_SEAMS": "1",
                     "REPRO_ADDON_MUTATION": "restore-unordered"})})
        b = cls.engine_build_from_derivation(ENGINE, self.DRV, text)
        self.assertEqual(b["mutation"], "restore-unordered")
        self.assertIs(b["testSeams"], True)

    def test_the_product_engine(self):
        text = json.dumps({self.DRV: self.drv_body(ENGINE, {})})
        b = cls.engine_build_from_derivation(ENGINE, self.DRV, text)
        self.assertEqual((b["mutation"], b["testSeams"]), ("", False))

    def test_a_derivation_of_another_output(self):
        text = json.dumps({self.DRV: self.drv_body(
            "/nix/store/22222222222222222222222222222222-other", {})})
        b = cls.engine_build_from_derivation(ENGINE, self.DRV, text)
        self.assertIn("error", b)
        self.assertNotIn("mutation", b)

    def test_unreadable_output(self):
        b = cls.engine_build_from_derivation(ENGINE, self.DRV, "not json")
        self.assertIn("error", b)
        self.assertNotIn("mutation", b)

    def test_a_failed_lookup_leaves_the_record_unresolved(self):
        def fails(argv):
            raise OSError("no nix here")
        b = cls.resolve_engine_build(ENGINE, run=fails)
        self.assertIn("error", b)
        rec = green("conv")
        rec["engineBuild"] = b
        self.assertFalse(cls.classify("conv-debian-13", rec)[0])


class TheEngineClosureIsTheAuthority(unittest.TestCase):
    """``reconcile_engine_build``: the closure's derivation decides the
    engine build, not a recorded ``engineBuild`` alone."""

    def resolver(self, mutation="", seams=False, error=None):
        def resolve(engine):
            if error:
                return {"closure": engine, "error": error}
            return {"closure": engine, "deriver": "/nix/store/x.drv",
                    "mutation": mutation, "testSeams": seams}
        return resolve

    def test_a_forged_engine_build(self):
        # The record claims the falsifier; the closure is the product engine.
        rec = cls.reconcile_engine_build(red_record("mutexec"),
                                         resolve=self.resolver())
        ok_, _, why = cls.classify("mutexec-debian-13", rec)
        self.assertFalse(ok_, why)
        self.assertIn("disagrees", why)
        # The other way round: a falsifier's closure recorded as the product.
        rec = green("conv")
        rec = cls.reconcile_engine_build(
            rec, resolve=self.resolver("apply-ignores-carried-state"))
        self.assertFalse(cls.classify("conv-debian-13", rec)[0])
        rec = green("convseam")
        rec = cls.reconcile_engine_build(rec, resolve=self.resolver())
        self.assertFalse(cls.classify("convseam-debian-13", rec)[0])

    def test_an_agreeing_engine_build(self):
        rec = cls.reconcile_engine_build(
            red_record("mutexec"),
            resolve=self.resolver("exec-first-command-only"))
        self.assertEqual(cls.classify("mutexec-debian-13", rec),
                         (True, "mutexec", "as expected"))

    def test_an_older_record_without_engine_build(self):
        rec = red_record("mutexec")
        del rec["engineBuild"]
        rec = cls.reconcile_engine_build(
            rec, resolve=self.resolver("exec-first-command-only"))
        self.assertTrue(cls.classify("mutexec-debian-13", rec)[0])
        rec = red_record("mutexec")
        del rec["engineBuild"]
        rec = cls.reconcile_engine_build(rec, resolve=self.resolver())
        self.assertFalse(cls.classify("mutexec-debian-13", rec)[0])

    def test_an_unresolvable_closure(self):
        # A recorded build is kept (the gate read it from the derivation);
        # without one the record is not as expected.
        rec = cls.reconcile_engine_build(
            red_record("mutexec"), resolve=self.resolver(error="gone"))
        self.assertTrue(cls.classify("mutexec-debian-13", rec)[0])
        rec = red_record("mutexec")
        del rec["engineBuild"]
        rec = cls.reconcile_engine_build(rec,
                                         resolve=self.resolver(error="gone"))
        self.assertFalse(cls.classify("mutexec-debian-13", rec)[0])

    def test_a_record_without_an_engine_is_left_alone(self):
        rec = green("adopt")
        def never(engine):
            raise AssertionError("resolved an engine the record does not name")
        self.assertIs(cls.reconcile_engine_build(rec, resolve=never), rec)
        self.assertNotIn("engineBuild", rec)


class TheCommandLine(unittest.TestCase):

    def run_cli(self, cell, rec):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "record.json"
            p.write_text(json.dumps(rec))
            return subprocess.run([sys.executable, str(SCRIPT), cell, str(p)],
                                  capture_output=True, text=True)

    def test_accepts_and_rejects(self):
        r = self.run_cli("adopt-debian-13", green("adopt"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("OK adopt-debian-13", r.stdout)
        r = self.run_cli("adopt-debian-13", {"verdict": "green", "steps": []})
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("UNEXPECTED", r.stdout)

    def test_the_table(self):
        r = subprocess.run([sys.executable, str(SCRIPT), "--table"],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        table = json.loads(r.stdout)
        self.assertEqual(table["build"]["mutexec"]["engine"],
                         "exec-first-command-only")
        self.assertIn("adopt", table["green"])


if __name__ == "__main__":
    unittest.main()
