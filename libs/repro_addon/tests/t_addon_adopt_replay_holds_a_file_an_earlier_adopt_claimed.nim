## The replay that finishes an interrupted ``repro system adopt`` holds a
## file an earlier adopt claimed (ReproOS Add-On Mode §11.2 step 3: "an
## adopt, including the replay that finishes it, writes nothing to any
## object other than the one it addresses. A file of the current generation
## that the ledger owns with other bytes than its declaration is held at its
## current bytes for that generation"; milestone A18).
##
## The re-assert unit replays an interrupted switch with ``replay: true``
## and no adopt addresses of its own (``reassert.nim``); the write-ahead plan
## names them (``PendingPlan.adopt``) and saves the collision pass's own
## decision for each resource (``toSaved``), so a file the adopt held is
## saved as ``update``, not as the hold. The replay must hold it again from
## the plan's addresses. Before the fix the file-class hold read the
## options' addresses: the replay decided ``update`` and wrote the file's
## declared bytes over the ones the earlier adopt claimed.
##
## Fixture: ``held.conf`` is owned by the ledger at the hand-written bytes
## an earlier adopt took (declared other, not converged since);
## ``claimed.conf`` is a hand-written file the interrupted adopt addresses.
##
## - the adopt replay holds ``held.conf`` (``no-op``, "held at its current
##   bytes", no ``update`` in the ledger diff) and adopts ``claimed.conf``
##   (positive control);
## - negative control: the replay of an ordinary apply over the same host
##   updates ``held.conf`` -- the fixture is an owned file that differs.
##
## The replay is planned (``planOnly``): ``applyGenerationUnrecorded``
## decides from the saved plan exactly as the replay that writes does (the
## plan returns after every decision, before the first write), and writes
## nothing. The files are /etc paths (the scope pass admits no other), made
## in a forked child that is root of its own user + mount namespace with a
## tmpfs over /etc; skipped, with a reason, where unprivileged user
## namespaces are disabled.
##
## Falsifying mutation (``scripts/run_addon_unit_mutation.sh``):
## ``-d:reproAddonMutation=adopt-replay-converges-held-file`` -- the file
## hold reads the options' adopt addresses again: the adopt-replay case goes
## red, the control stays green.
##
## *Mocking.* The dpkg database is an empty fixture and the unit provider
## answers "not-found" (the build host is not a matrix base). The write-ahead
## plan is written by the test (``writePendingPlan``) with the entries
## ``toSaved`` records -- the observations from the adopt's own plan, the
## verdict the collision pass decided -- since interrupting a real switch
## after its plan needs a root apply on a matrix base (a VM gate). The
## parser, the scope and collision passes, ``readPendingPlan``,
## ``savedDecision`` and the hold are the production ones.

import std/[json, options, os, posix, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip
import repro_infra
import repro_addon/addon_apply
import repro_addon/base_identity
import repro_addon/collision
import repro_addon/fingerprint
import repro_addon/ledger
import repro_addon/pending_plan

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

when defined(linux):
  var
    CloneNewUser {.importc: "CLONE_NEWUSER", header: "<sched.h>".}: cint
    CloneNewNs {.importc: "CLONE_NEWNS", header: "<sched.h>".}: cint
    MsRec {.importc: "MS_REC", header: "<sys/mount.h>".}: culong
    MsPrivate {.importc: "MS_PRIVATE", header: "<sys/mount.h>".}: culong
  proc c_unshare(flags: cint): cint {.importc: "unshare", header: "<sched.h>".}
  proc c_mount(source, target, fstype: cstring; flags: culong;
               data: pointer): cint {.importc: "mount",
                                      header: "<sys/mount.h>".}

  proc inEtcNamespace(body: proc (): seq[string]): tuple[code: int;
                                                        failures: seq[string]] =
    ## ``body`` in a forked child that is root of its own user + mount
    ## namespace, with a private tmpfs over /etc (an ``fs.systemFile`` is
    ## an /etc path, and the collision pass reads it there). Code 77: no
    ## unprivileged user namespaces.
    let report = getTempDir() / ("t-addon-adopt-replay-" &
                                 $getCurrentProcessId() & ".report")
    removeFile(report)
    let uid = getuid()
    let gid = getgid()
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      var code = 0
      try:
        if c_unshare(CloneNewUser or CloneNewNs) != 0: exitnow(77)
        writeFile("/proc/self/setgroups", "deny")
        writeFile("/proc/self/uid_map", "0 " & $uid & " 1")
        writeFile("/proc/self/gid_map", "0 " & $gid & " 1")
        doAssert c_mount(nil, "/", nil, MsRec or MsPrivate, nil) == 0
        doAssert c_mount("tmpfs", "/etc", "tmpfs", 0,
                         cast[pointer](cstring"mode=0755")) == 0
        let failures = body()
        writeFile(report, failures.join("\n"))
        if failures.len > 0: code = 1
      except CatchableError as ex:
        writeFile(report, "child raised: " & ex.msg)
        code = 1
      exitnow(cint(code))
    var status: cint
    doAssert waitpid(pid, status, 0) == pid
    result.code = if WIFEXITED(status): int(WEXITSTATUS(status)) else: 128
    if fileExists(report):
      let text = readFile(report)
      if text.len > 0: result.failures = text.splitLines()
      removeFile(report)

template withEtc(body: untyped) =
  when not defined(linux):
    skip("the mount namespace this case writes /etc in is Linux-only")
  else:
    let outcome = inEtcNamespace(proc (): seq[string] =
      var failures {.inject.}: seq[string]
      body
      failures)
    if outcome.code == 77:
      skip("unprivileged user namespaces are disabled on this kernel; " &
        "the fixture's files cannot be made at their /etc paths")
    else:
      for f in outcome.failures: checkpoint f
      check outcome.code == 0
      check outcome.failures.len == 0

proc expect(failures: var seq[string]; ok: bool; what: string) =
  if not ok: failures.add(what)

const
  ReplayPrefix = "/etc/repro-adopt-replay/"
  HeldPath = ReplayPrefix & "held.conf"          # adopted by an earlier adopt
  HeldAddress = "systemFile:" & HeldPath
  HeldOnHost = "held=hand-written\n"
  HeldDeclared = "held=declared\n"
  ClaimedPath = ReplayPrefix & "claimed.conf"    # the interrupted adopt's
  ClaimedAddress = "systemFile:" & ClaimedPath
  ClaimedOnHost = "claimed=hand-written\n"
  ClaimedDeclared = "claimed=declared\n"
  ReplayAddOn = "addOn {\n  managedEtcPrefixes = [\"" & ReplayPrefix &
    "\"]\n}\n\n"

proc fileStanza(path, content: string): string =
  "fs.systemFile {\n  path = \"" & path & "\"\n  content = " &
    escapeJson(content) & "\n}\n\n"

type ReplayHost = object
  state: string
  driver: CollisionDriver
  ledger: Ledger

proc replayHost(root: string): ReplayHost =
  ## The current generation an earlier adopt left: ``held.conf`` declared
  ## ``HeldDeclared``, owned by the ledger at the hand-written bytes it
  ## was adopted with (not converged since). ``claimed.conf`` is a
  ## hand-written file the profile now declares and the ledger does not
  ## list. Built inside the /etc namespace.
  createDir(ReplayPrefix)
  writeFile(HeldPath, HeldOnHost)
  writeFile(ClaimedPath, ClaimedOnHost)
  result.state = root / "system"
  createDir(result.state / "addon")
  writeFile(result.state / "addon" / "own.profile", "")
  writeFile(result.state / "addon" / "user.profile",
            ReplayAddOn & fileStanza(HeldPath, HeldDeclared))
  let held = parseSystemProfile(fileStanza(HeldPath, HeldDeclared)).resources[0]
  var e = systemFileEntry(held)
  e.collision = "adopt"
  result.ledger = Ledger(generation: "g1", entries: @[e])
  writeLedger(ledgerCopyPath(result.state), result.ledger)
  createDir(root / "dpkg" / "var/lib/dpkg/info")
  writeFile(root / "dpkg" / "var/lib/dpkg/status", "")
  result.driver = newDpkgDriver(root / "dpkg",
    proc(u: string): UnitProvision {.gcsafe.} =
      UnitProvision(loadState: "not-found"))

proc fixtureBase(): Option[BaseIdentity] =
  # The build host is not a matrix base; the plan is over a fixture.
  some(BaseIdentity(id: "debian", versionId: "13", architecture: "amd64"))

proc savedFile(h: ReplayHost; plan: AddonApplyResult; address, path,
               verdict, onHost: string): SavedPlan =
  ## What the interrupted switch's write-ahead plan holds for one file
  ## (``toSaved``): the collision pass's own observation and its decision
  ## as made, before any hold (``decisions``, not the reported verdict).
  result = SavedPlan(address: address, targetPath: path, verdict: verdict,
    observedSha256: sha256Hex(onHost), form: "copy")
  for c in plan.collisions:
    if c.address == address:
      result.observation = c.observation
      # A held file's reported reason is the hold's, not the decision's.
      if c.verdict == verdict: result.reason = c.reason
  if verdict == $cvAdopt:
    # An adoption's displaced bytes were preserved at plan time.
    let preserved = h.state / "addon" / "preserved" / sha256Hex(onHost)
    createDir(parentDir(preserved))
    writeFile(preserved, onHost)
    result.collision = "adopt"
    result.preserved = preserved

proc replayOf(h: ReplayHost; plan: PendingPlan): AddonApplyResult =
  ## The re-assert unit's replay (``reassert.nim``: ``replay: true``, no
  ## adopt addresses of its own) of the interrupted switch whose
  ## write-ahead plan is ``plan``, planned: it decides from the saved plan
  ## exactly as the replay that writes does, and writes nothing.
  writePendingPlan(h.state, plan)
  runAddonApply(AddonApplyOptions(stateDir: h.state, hostIdentity: "adopt-tb",
    replay: true, purpose: "replay", planOnly: true, driver: h.driver,
    baseIdentity: fixtureBase()))

suite "the replay of an interrupted adopt holds a file an earlier adopt claimed":
  test "the adopt replay holds the earlier adopted file and adopts the addressed one":
    let root = createTempDir("a18-adopt-replay-", "")
    defer: removeDir(root)
    withEtc:
      let h = replayHost(root)
      let target = ReplayAddOn & fileStanza(HeldPath, HeldDeclared) &
                   fileStanza(ClaimedPath, ClaimedDeclared)
      # The adopt as the operator ran it, planned: the hold is there.
      let adopt = runAddonApply(AddonApplyOptions(stateDir: h.state,
        hostIdentity: "adopt-tb", userProfileText: target,
        adoptAddresses: @[ClaimedAddress], planOnly: true, driver: h.driver,
        baseIdentity: fixtureBase()))
      failures.expect(verdictOf(adopt, ClaimedAddress) == $cvAdopt,
        "the adopt plans the claimed file " & verdictOf(adopt, ClaimedAddress))
      failures.expect(verdictOf(adopt, HeldAddress) == $cvNoOp,
        "the adopt plans the held file " & verdictOf(adopt, HeldAddress))
      # Interrupted after its write-ahead plan: the held file was decided
      # `update` by the collision pass and held after it, so the plan
      # saves `update`; the replay must hold it again.
      let r = h.replayOf(PendingPlan(targetUserText: target,
        fromUserText: readFile(h.state / "addon" / "user.profile"),
        fromLedgerText: render(h.ledger), adopt: @[ClaimedAddress],
        storedTargetRecorded: true,
        plans: @[h.savedFile(adopt, HeldAddress, HeldPath, $cvUpdate,
                             HeldOnHost),
                 h.savedFile(adopt, ClaimedAddress, ClaimedPath, $cvAdopt,
                             ClaimedOnHost)]))
      failures.expect(verdictOf(r, ClaimedAddress) == $cvAdopt,
        "the replay plans the claimed file " & verdictOf(r, ClaimedAddress))
      failures.expect(diffNames(r, $cvAdopt, ClaimedAddress),
        "the replay's ledger diff does not adopt the claimed file")
      failures.expect(verdictOf(r, HeldAddress) == $cvNoOp,
        "the replay plans the held file " & verdictOf(r, HeldAddress) &
        " (" & reasonOf(r, HeldAddress) & "): it would write its " &
        "declared bytes over the ones the earlier adopt claimed")
      failures.expect("held at its current bytes" in reasonOf(r, HeldAddress),
        "the held file's reason: " & reasonOf(r, HeldAddress))
      failures.expect(not diffNames(r, $cvUpdate, HeldAddress),
        "the replay's ledger diff updates the held file")
      failures.expect(readFile(HeldPath) == HeldOnHost,
        "the plan changed the held file")

  test "negative control: the replay of an ordinary apply converges the same file":
    # The fixture is what the hold is for: the file is the ledger's and
    # other than declared, so a replay that is not an adopt updates it.
    let root = createTempDir("a18-apply-replay-", "")
    defer: removeDir(root)
    withEtc:
      let h = replayHost(root)
      let target = ReplayAddOn & fileStanza(HeldPath, HeldDeclared)
      let apply = runAddonApply(AddonApplyOptions(stateDir: h.state,
        hostIdentity: "adopt-tb", userProfileText: target, planOnly: true,
        driver: h.driver, baseIdentity: fixtureBase()))
      failures.expect(verdictOf(apply, HeldAddress) == $cvUpdate,
        "the apply plans the file " & verdictOf(apply, HeldAddress))
      let r = h.replayOf(PendingPlan(targetUserText: target,
        fromUserText: readFile(h.state / "addon" / "user.profile"),
        fromLedgerText: render(h.ledger), storedTargetRecorded: true,
        plans: @[h.savedFile(apply, HeldAddress, HeldPath, $cvUpdate,
                             HeldOnHost)]))
      failures.expect(verdictOf(r, HeldAddress) == $cvUpdate,
        "the replay plans the file " & verdictOf(r, HeldAddress))
      failures.expect(diffNames(r, $cvUpdate, HeldAddress),
        "the replay's ledger diff does not update the file")
