## A ``runquotad`` from another build makes way for the one this install
## would start, and never at the expense of a build in flight.
##
## THE DEFECT. On Windows the daemon reprobuild starts outlives every build
## (``releaseAutoRunQuotaProcess`` deliberately leaves it running), and each
## later invocation adopts whatever answers on the pipe. After an installer
## replaced the bundle, the old ``runquotad`` kept serving the new ``repro``
## from the old image for as long as its user stayed logged on, and nothing
## reported it (reprobuild-pm issue
## 2026-10-26-windows-runquotad-from-a-replaced-bundle-keeps-serving-the-new-repro;
## reprobuild-specs/RunQuota-Host-Configuration.md, "A daemon from another
## build makes way").
##
## WHAT THIS RUNS. ``decideRunQuotaHandover`` -- the decision the adoption
## arm of ``startAutoRunQuotaIfNeeded`` makes on Windows, and since 2026-11-11
## for the shared per-user daemon on POSIX too -- against a real
## ``runquotad`` on a private endpoint, with a real ``runquotad`` image as the
## candidate. "Another build" is a byte-for-byte copy of that image with
## bytes appended: a file whose content digest differs, which is the whole of
## what distinguishes two builds to this check.
## On POSIX each case selects the official private policy for daemon and
## clients, independently of NSS service accounts, then restores the caller's
## socket and scope. Windows keeps its existing named-pipe policy. Endpoint
## modes remain owner-only.
##
## WHY NOT ``startAutoRunQuotaIfNeeded`` ITSELF, ON WINDOWS. There it reaches
## the fixed host-wide pipe the host's own daemon serves; driving it would
## retire that daemon. On POSIX it reaches the per-user endpoint, which a test
## can isolate (``RUNQUOTA_USER_ENDPOINT_DIR``), so the last case drives it
## end to end: a daemon of another build on that endpoint retires, and this
## install's starts in its place (reprobuild-pm
## ``spec/RunQuota-Host-Configuration.md``, "The shared per-user daemon
## (POSIX)").
##
## A BUSY DAEMON IS JOINED, NOT RETIRED (since 2026-12-03). Before, a busy
## daemon of another build was marked retiring and
## exited after its last client, so two current images retired each other's
## daemon in turn. Now it declines, is adopted and held, and stays; only an
## idle one makes way. The two-image war itself is pinned end to end by
## ``t_two_runquota_images_do_not_retire_each_other``.
##
## FALSIFIABILITY. Make the daemon retire regardless of digest and the first
## case fails (the daemon exits); make it exit while a client is connected
## and the third fails (the held lease's daemon is gone); drop the hold the
## adopter keeps and the third fails too (the daemon idles away before the
## adopting build opened its session); let a busy daemon be marked retiring
## again and the first and third fail (it exits once released).
##
## NO MOCKS. A real daemon, real images, the real client library.

import std/[json, os, osproc, strutils, unittest]

import repro_cli_support
import repro_runquota
import repro_test_support
when defined(posix):
  import repro_test_support/per_user_runquota
import repro_test_support/process_fixtures
import runquota_client
import runquota_core
import runquota_core/image_digest
import runquota_protocol

const MiB = 1024'u64 * 1024'u64

type
  Fixture = object
    root: string
    socket: string
    daemon: Process

proc startDaemon(repoRoot, root, socket: string): Process =
  result = startProcess(requireRunQuotaDaemonBin(repoRoot),
    args = @["--socket", socket,
      "--host-config", root / "runquotad.toml",
      "--host-identity-file", root / "host-id",
      "--no-write-stats", "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable"],
    options = {poUsePath, poParentStreams})
  when defined(posix):
    # Own failure before start() can return its Fixture to a caller's defer.
    terminateAtProcessExit(processID(result))
  for _ in 0 ..< 400:
    if isRunQuotaDaemonReachable():
      when defined(posix):
        doAssert getFilePermissions(socket.parentDir) ==
          {fpUserRead, fpUserWrite, fpUserExec}
        doAssert getFilePermissions(socket) == {fpUserRead, fpUserWrite}
      return
    sleep(25)
  raise newException(OSError, "runquotad did not become reachable at " &
    socket)

proc start(repoRoot, tag: string): Fixture =
  result.root = getTempDir() / ("repro-rq-makeway-" & tag & "-" &
    $getCurrentProcessId())
  releaseDirAtProcessExit(result.root)
  removeDir(result.root)
  createDir(result.root)
  result.socket = runquotaSocketEndpoint("repro-rq-makeway-" & tag & "-" &
    $getCurrentProcessId())
  when not defined(windows):
    releaseDirAtProcessExit(result.socket.parentDir)
    removeDir(result.socket.parentDir)
  putEnv("RUNQUOTA_SOCKET", result.socket)
  result.daemon = startDaemon(repoRoot, result.root, result.socket)

proc exitCode(fixture: var Fixture; budgetMs = 15_000): int =
  ## The daemon's exit status within ``budgetMs``, or -1 if it still runs.
  result = fixture.daemon.waitForExit(budgetMs)
  if fixture.daemon.running:
    result = -1

proc stop(fixture: var Fixture) =
  if fixture.daemon != nil:
    if fixture.daemon.running:
      fixture.daemon.terminate()
      discard fixture.daemon.waitForExit(5000)
    fixture.daemon.close()
    fixture.daemon = nil
  delEnv("RUNQUOTA_SOCKET")
  removeDir(fixture.root)
  when not defined(windows):
    removeDir(fixture.socket.parentDir)

proc startOtherBuildDaemon(other, socket, root: string;
                           extra: seq[string]): Process =
  ## The other build's daemon on the per-user `socket`, with the budget flags
  ## an operator started it with (`extra`), once it answers.
  result = startProcess(other,
    args = @["--socket", socket,
      "--host-config", root / "runquotad.toml",
      "--host-identity-file", root / "host-id",
      "--no-write-stats", "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable"] & extra,
    options = {poParentStreams})
  when defined(posix):
    terminateAtProcessExit(processID(result))
  for _ in 0 ..< 400:
    if isRunQuotaDaemonReachable():
      return
    sleep(25)
  raise newException(OSError, "the other build's runquotad did not answer")

proc servingTopology(): JsonNode =
  ## What the daemon now serving the default endpoint reports of its budget.
  var client = connectDefault()
  defer: client.close()
  parseJson(client.inspectionJson("topology"))

proc servingMemoryBytes(topology: JsonNode): uint64 =
  for machine in topology["machines"]:
    if machine["id"].getStr == DefaultMachineId:
      return uint64(machine["memory_bytes"].getBiggestInt)

proc servingCpuMilli(topology: JsonNode): int64 =
  for machine in topology["machines"]:
    if machine["id"].getStr == DefaultMachineId:
      return machine["cpu_milli"].getBiggestInt

proc servingPool(topology: JsonNode; name: string): tuple[units: int;
                                                          source: string] =
  if topology.hasKey("pools"):
    for pool in topology["pools"]:
      if pool["name"].getStr == name:
        return (pool["units"].getInt, pool{"source"}.getStr)

proc pinnedByFlags(topology: JsonNode): seq[string] =
  for key in topology["host_config"]["pinned_by_flags"]:
    result.add(key.getStr)

proc anotherBuild(image, root: string): string =
  ## A file that is ``image`` plus a trailer: its digest differs, and that is
  ## all "another build" means to the check under test.
  result = root / addFileExt("runquotad-other", ExeExt)
  writeFile(result, readFile(image) & "\nanother build\n")

suite "a runquotad from another build makes way":
  let repoRoot = getCurrentDir()
  let image = requireRunQuotaDaemonBin(repoRoot)
  setup:
    let socketWasSet = existsEnv("RUNQUOTA_SOCKET")
    let priorSocket = getEnv("RUNQUOTA_SOCKET")
    when defined(posix):
      let scopeWasSet = existsEnv("RUNQUOTA_ENDPOINT_SCOPE")
      let priorScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE")
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  teardown:
    if socketWasSet: putEnv("RUNQUOTA_SOCKET", priorSocket)
    else: delEnv("RUNQUOTA_SOCKET")
    when defined(posix):
      if scopeWasSet: putEnv("RUNQUOTA_ENDPOINT_SCOPE", priorScope)
      else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")

  test "the daemon this install would start is adopted, held, and keeps running":
    var fixture = start(repoRoot, "same")
    defer: fixture.stop()
    defer: releaseAdoptedDaemonHold()
    let report = decideRunQuotaHandover(image)
    check report.handover == rhAdopt
    check report.note == ""
    check holdsAdoptedDaemon()
    sleep(300)
    check fixture.daemon.running
    check isRunQuotaDaemonReachable()
    # ANOTHER INSTALL ASKS IT TO GO while this invocation has adopted it but
    # has not opened its session yet. The hold is the other client it is
    # told about, so the daemon is BUSY: it declines and is not marked
    # retiring. Until 2026-12-03 it answered
    # `retiring` and exited the moment the hold was released, which is the
    # war two current images fought over a user's daemon.
    var other = runquota_client.connectDefault()
    let asked = other.retireDaemon(
      expectedImageDigest = imageDigestOf(anotherBuild(image, fixture.root)),
      reason = "another install")
    other.close()
    check asked.decision == retirementDeclined
    check asked.otherConnections == 1'u32
    sleep(500)
    check fixture.daemon.running
    check isRunQuotaDaemonReachable()
    releaseAdoptedDaemonHold()
    check not holdsAdoptedDaemon()
    # NOT RETIRED, so released it stays (`fixture.stop` ends it).
    sleep(500)
    check fixture.daemon.running
    check isRunQuotaDaemonReachable()

  test "an idle daemon from another build exits and frees the endpoint":
    var fixture = start(repoRoot, "idle")
    defer: fixture.stop()
    let report = decideRunQuotaHandover(anotherBuild(image, fixture.root))
    check report.handover == rhVacated
    check report.note == ""
    check fixture.exitCode() == 0
    check not isRunQuotaDaemonReachable()
    # The endpoint is free for the daemon this install starts in its place:
    # on Windows the pipe is created first-instance-only, so this bind needs
    # every instance of the old daemon's pipe closed.
    fixture.daemon.close()
    fixture.daemon = startDaemon(repoRoot, fixture.root, fixture.socket)
    var client = runquota_client.connectDefault()
    var session = client.registerSession("replacement", "1")
    var lease = session.requestLease(resourceRequest("after", milliCpu(100),
      bytes(1'u64 * MiB)))
    check lease.active
    lease.release()
    session.closeSession()
    client.close()

  test "a busy daemon from another build is joined and held, and stays after its last client":
    var fixture = start(repoRoot, "busy")
    defer: fixture.stop()
    defer: releaseAdoptedDaemonHold()
    var holder = runquota_client.connectDefault()
    var held = holder.registerSession("in flight", "1")
    var lease = held.requestLease(resourceRequest("held", milliCpu(100),
      bytes(1'u64 * MiB)))
    require lease.active
    let report = decideRunQuotaHandover(anotherBuild(image, fixture.root))
    # JOINED, and told why: cutting off the build in flight is not an option,
    # and a busy daemon is not marked retiring (rule 1 of "one user, two
    # images, no war"; it used to be, and exited after its last client).
    check report.handover == rhAdopt
    check "is from another build than" in report.note
    check "is serving other clients, so this build joins it" in report.note
    check holdsAdoptedDaemon()
    sleep(300)
    check fixture.daemon.running
    # The build in flight is still served.
    var second = held.requestLease(resourceRequest("second", milliCpu(100),
      bytes(1'u64 * MiB)))
    check second.active
    second.release()
    lease.release()
    held.closeSession()
    holder.close()
    # THE ADOPTER'S HOLD KEEPS IT. The client it was busy with is gone, but
    # the build that adopted it has not opened its own session yet; a daemon
    # that exited now would leave that build with no daemon at all.
    sleep(500)
    check fixture.daemon.running
    check isRunQuotaDaemonReachable()
    var adopted = runquota_client.connectDefault()
    var adoptedSession = adopted.registerSession("adopter", "1")
    var adoptedLease = adoptedSession.requestLease(resourceRequest("adopted",
      milliCpu(100), bytes(1'u64 * MiB)))
    check adoptedLease.active
    adoptedLease.release()
    adoptedSession.closeSession()
    adopted.close()
    # Released, the daemon STAYS: nothing marked it retiring. The next build
    # of this install that finds it idle makes it go (the idle case above).
    releaseAdoptedDaemonHold()
    check not holdsAdoptedDaemon()
    sleep(500)
    check fixture.daemon.running
    check isRunQuotaDaemonReachable()

  test "a candidate that proves nothing asks nothing":
    var fixture = start(repoRoot, "nothing")
    defer: fixture.stop()
    check decideRunQuotaHandover("").handover == rhAdopt
    check decideRunQuotaHandover(fixture.root / "no-such-runquotad").handover ==
      rhAdopt
    sleep(300)
    check fixture.daemon.running

  when defined(posix):
    test "the per-user daemon of another build makes way for this install's":
      let isolated = isolateUserRunQuota()
      var startedPid = 0
      let savedBin = getEnv("RUNQUOTAD_BIN")
      let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
      defer:
        releaseAdoptedDaemonHold()
        isolated.release(startedPid)
        putEnv("RUNQUOTAD_BIN", savedBin)
        putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
      let root = getTempDir() / ("repro-rq-makeway-user-" &
        $getCurrentProcessId())
      releaseDirAtProcessExit(root)
      removeDir(root)
      createDir(root)
      createDir(isolated.dir)
      setFilePermissions(isolated.dir, {fpUserRead, fpUserWrite, fpUserExec})
      # The OTHER build's daemon, already serving the per-user endpoint, idle.
      let other = anotherBuild(image, root)
      setFilePermissions(other, {fpUserRead, fpUserWrite, fpUserExec})
      # The per-user socket an earlier `repro` published, WITH its private
      # scope: `isolateUserRunQuota` clears the scope `setup` set, and a
      # daemon started without it takes the host policy wherever NSS knows
      # a `runquota` user, and refuses this scratch directory.
      isolated.enterPerUserPath()
      var old = startProcess(other,
        args = @["--socket", isolated.socket,
          "--host-config", root / "runquotad.toml",
          "--host-identity-file", root / "host-id",
          "--no-write-stats", "--ambient-sample-interval-millis", "0",
          "--memory-pressure-source", "unavailable"],
        options = {poParentStreams})
      terminateAtProcessExit(processID(old))
      var up = false
      for _ in 0 ..< 400:
        if isRunQuotaDaemonReachable():
          up = true
          break
        sleep(25)
      require up
      let oldPid = processID(old)
      # The scope was for the daemon started by hand above. The inherited
      # per-user socket alone takes the auto-start to the per-user path, so
      # dropping the scope here leaves the auto-start to publish it, and the
      # scope check below grades that publication.
      delEnv("RUNQUOTA_ENDPOINT_SCOPE")
      putEnv("RUNQUOTAD_BIN", image)
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      # The invocation inherits the per-user socket an earlier `repro`
      # published, and runs adopt-or-start on it.
      var daemon = startAutoRunQuotaIfNeeded(false)
      defer: releaseAutoRunQuotaProcess(daemon)
      # Asked to retire with no other client, the old daemon exits 0 and this
      # install's daemon is started in its place, and held.
      check old.waitForExit(15_000) == 0
      old.close()
      require daemon != nil
      startedPid = processID(daemon)
      check startedPid != oldPid
      check holdsAdoptedDaemon()
      check getEnv("RUNQUOTA_SOCKET") == isolated.socket
      check getEnv("RUNQUOTA_ENDPOINT_SCOPE") == "private"
      when defined(linux):
        check lifetimeLockHolderPid(isolated.socket) == startedPid

  # THE SETTINGS AN OPERATOR PINNED SURVIVE THE HANDOVER. An operator caps
  # the per-user daemon by starting it with
  # budget flags, as the fleet's memory guard asked of bare-001 (16 GiB).
  # Before this, a `repro` of another install retired it and started its own
  # with no flags: the cap was gone, silently, at the next image change.
  # FALSIFIABILITY: start the replacement without the carried flags and the
  # first two cases fail (the default memory, no pool, nothing pinned);
  # retire a daemon whose pins cannot be carried and the third fails (the
  # old daemon exits).

  when defined(posix):
    proc handoverWorld(name: string): tuple[root, other: string] =
      result.root = getTempDir() / ("repro-rq-carry-" & name & "-" &
        $getCurrentProcessId())
      releaseDirAtProcessExit(result.root)
      removeDir(result.root)
      createDir(result.root)
      result.other = anotherBuild(image, result.root)
      setFilePermissions(result.other, {fpUserRead, fpUserWrite, fpUserExec})

    test "the replacement of a retired daemon keeps the budget it pinned":
      let isolated = isolateUserRunQuota()
      var startedPid = 0
      let savedBin = getEnv("RUNQUOTAD_BIN")
      let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
      defer:
        releaseAdoptedDaemonHold()
        isolated.release(startedPid)
        putEnv("RUNQUOTAD_BIN", savedBin)
        putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
      let world = handoverWorld("idle")
      createDir(isolated.dir)
      setFilePermissions(isolated.dir, {fpUserRead, fpUserWrite, fpUserExec})
      isolated.enterPerUserPath()
      const Cap = 16'u64 * 1024'u64 * MiB
      var old = startOtherBuildDaemon(world.other, isolated.socket,
        world.root, @["--memory-bytes", $Cap, "--cpu-milli", "4000",
          "--pool", "gpu=2"])
      let before = servingTopology()
      require servingMemoryBytes(before) == Cap
      putEnv("RUNQUOTAD_BIN", image)
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      var daemon = startAutoRunQuotaIfNeeded(false)
      defer: releaseAutoRunQuotaProcess(daemon)
      check old.waitForExit(15_000) == 0
      old.close()
      require daemon != nil
      startedPid = processID(daemon)
      # This install's daemon, with the old one's pins.
      let after = servingTopology()
      check servingMemoryBytes(after) == Cap
      check servingCpuMilli(after) == 4000
      check servingPool(after, "gpu") == (2, "flag")
      let pinned = pinnedByFlags(after)
      check "machine.memory_bytes" in pinned
      check "machine.cpu_milli" in pinned
      check "pools.gpu" in pinned
      # The carried settings were consumed by the start that applied them,
      # and the replacement does not idle out: after an idle exit the next
      # start would have nothing to carry, and the cap would be lost then.
      check not fileExists(carriedSettingsPath(isolated.socket))
      when defined(linux):
        let cmdline = readFile("/proc/" & $startedPid & "/cmdline")
        check "--idle-exit-after" notin cmdline
        check "--memory-bytes" in cmdline

    test "flags left for a daemon that has since gone are not applied":
      let isolated = isolateUserRunQuota()
      var startedPid = 0
      let savedBin = getEnv("RUNQUOTAD_BIN")
      let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
      defer:
        releaseAdoptedDaemonHold()
        isolated.release(startedPid)
        putEnv("RUNQUOTAD_BIN", savedBin)
        putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
      let world = handoverWorld("stale")
      createDir(isolated.dir)
      setFilePermissions(isolated.dir, {fpUserRead, fpUserWrite, fpUserExec})
      isolated.enterPerUserPath()
      # A request once left flags for a daemon an operator then replaced by
      # hand with this install's, unpinned.
      writeCarriedSettings(isolated.socket, @["--memory-bytes", "1048576"])
      var current = startOtherBuildDaemon(image, isolated.socket, world.root,
        @[])
      startedPid = processID(current)
      putEnv("RUNQUOTAD_BIN", image)
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      var adopted = startAutoRunQuotaIfNeeded(false)
      check adopted == nil
      releaseAutoRunQuotaProcess(adopted)
      # Adopted as this install's own; the stale flags are gone, so no later
      # start can apply them.
      check not fileExists(carriedSettingsPath(isolated.socket))
      current.close()

    test "a busy daemon's pins survive until the next build starts its " &
        "replacement":
      let isolated = isolateUserRunQuota()
      var startedPid = 0
      let savedBin = getEnv("RUNQUOTAD_BIN")
      let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
      defer:
        releaseAdoptedDaemonHold()
        isolated.release(startedPid)
        putEnv("RUNQUOTAD_BIN", savedBin)
        putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
      let world = handoverWorld("busy")
      createDir(isolated.dir)
      setFilePermissions(isolated.dir, {fpUserRead, fpUserWrite, fpUserExec})
      isolated.enterPerUserPath()
      const Cap = 12'u64 * 1024'u64 * MiB
      var old = startOtherBuildDaemon(world.other, isolated.socket,
        world.root, @["--memory-bytes", $Cap])
      # Another client keeps the old daemon serving after it agrees to go.
      var otherClient = connectDefault()
      putEnv("RUNQUOTAD_BIN", image)
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      block firstBuild:
        var adopted = startAutoRunQuotaIfNeeded(false)
        # Adopted, not replaced: it still serves its other client.
        check adopted == nil
        releaseAutoRunQuotaProcess(adopted)
      releaseAdoptedDaemonHold()
      otherClient.close()
      # A busy daemon was joined, not retired, so it is still there, idle.
      sleep(500)
      check old.running
      # The next build finds it idle, makes it go, and starts the
      # replacement, with the old daemon's cap.
      var daemon = startAutoRunQuotaIfNeeded(false)
      defer: releaseAutoRunQuotaProcess(daemon)
      check old.waitForExit(15_000) == 0
      old.close()
      require daemon != nil
      startedPid = processID(daemon)
      let after = servingTopology()
      check servingMemoryBytes(after) == Cap
      check "machine.memory_bytes" in pinnedByFlags(after)

    test "a daemon whose pins cannot be carried is not asked to make way":
      let isolated = isolateUserRunQuota()
      let savedBin = getEnv("RUNQUOTAD_BIN")
      let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
      let world = handoverWorld("uncarried")
      createDir(isolated.dir)
      setFilePermissions(isolated.dir, {fpUserRead, fpUserWrite, fpUserExec})
      isolated.enterPerUserPath()
      # An admission wait pinned by flag: nothing reports its value, so a
      # replacement could not be started with it.
      var old = startOtherBuildDaemon(world.other, isolated.socket,
        world.root, @["--admission-max-wait-millis", "45000"])
      let oldPid = processID(old)
      defer:
        releaseAdoptedDaemonHold()
        isolated.release(oldPid)
        putEnv("RUNQUOTAD_BIN", savedBin)
        putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
        if old.running:
          old.terminate()
          discard old.waitForExit(5000)
        old.close()
      putEnv("RUNQUOTAD_BIN", image)
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      var adopted = startAutoRunQuotaIfNeeded(false)
      check adopted == nil
      releaseAutoRunQuotaProcess(adopted)
      releaseAdoptedDaemonHold()
      # It was adopted and left serving: still running after its last
      # client went.
      sleep(1500)
      check old.running
      check "admission.max-wait" in pinnedByFlags(servingTopology())
