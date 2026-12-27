## Every command stats key reprobuild hands RunQuota for an action fits
## RunQuota's 64-byte limit, so two actions keep two histories.
##
## When a recipe declares no ``commandStatsId``, the action's id becomes its
## key (``runtime_core``'s action spec, and the engine's ``payload.id``
## fallbacks), and an id is a dotted path of any length. RunQuota's protocol
## cuts a key past ``MaxCommandStatsIdBytes`` without an error, so before
## ``runQuotaStatsKey`` two actions whose ids shared their first 64 bytes were
## recorded under one key, pooling their durations, peak memory and learned
## lease size.
##
## Each case sends a key the way the engine sends it -- through
## ``toRunQuotaRequest`` and ``toCandidate`` for an offered lease, through
## ``runQuotaStatsKey`` for a sub-lease, ``helperCliArgs`` for a launch
## through the RunQuota helper, and ``actionMemoryCapReport`` for the remedy
## a breach prints -- and then reads back the key RunQuota keeps, through the
## protocol's own encoder and decoder, which is where an over-long key is cut.
##
## MOCK POLICY -- NO MOCKS. The encoders and decoders are RunQuota's real
## ``runquota_protocol``; no daemon is needed, because the cut happens in the
## decoder every daemon runs.

import std/[strutils, unittest]

import runquota_client
import runquota_protocol
import runquota_core/memory_cap
import repro_core/command_stats_key
import repro_runquota

const SharedPath =
  "consumer-package-with-a-long-name.integration-tests.fixtures.generate"
  ## A dotted action-id prefix longer than RunQuota's limit, so two ids that
  ## start with it differ only past the 64th byte.

const FirstId = SharedPath & ".first-part"
const SecondId = SharedPath & ".second-part"

proc actionRequest(id: string): ReproResourceRequest =
  ## The request the engine builds for an action whose recipe declared no
  ## ``commandStatsId``: the id is the key.
  ReproResourceRequest(label: id, commandStatsId: id)

proc keyOfferRecords(request: ReproResourceRequest): string =
  ## The key RunQuota records for ``request`` offered as a candidate: the
  ## path ``offerWithRunQuotaBatch`` takes, through the candidate-offer
  ## encoder and decoder.
  var decoded: CandidateOfferMessage
  doAssert decodeCandidateOffer(encodeCandidateOffer(CandidateOfferMessage(
    candidates: @[toCandidate(1'u64, request.toRunQuotaRequest())])), decoded)
  doAssert decoded.candidates.len == 1
  decoded.candidates[0].commandStatsId

proc keyLeaseRequestRecords(key: string): string =
  ## The key RunQuota records for a single lease request under ``key``.
  var decoded: LeaseRequestMessage
  doAssert decodeLeaseRequest(
    encodeLeaseRequest(LeaseRequestMessage(commandStatsId: key)), decoded)
  decoded.commandStatsId

proc keySubLeaseRecords(request: ReproResourceRequest): string =
  ## The key RunQuota records for a sub-lease asked for on ``request``'s
  ## behalf (``leaseWaiting``, ``offerDecisions``, ``beginReport``).
  var decoded: RequestSubLeaseMessage
  doAssert decodeRequestSubLease(encodeRequestSubLease(
    RequestSubLeaseMessage(commandStatsId: request.runQuotaStatsKey)),
    decoded)
  decoded.commandStatsId

proc helperStatsArg(request: ReproResourceRequest): string =
  ## The stats key ``helperCliArgs`` hands the RunQuota helper.
  for arg in helperCliArgs(request, ReproCommandSpec(argv: @["true"]),
                           "result.json"):
    if arg.startsWith("--stats="):
      return arg["--stats=".len .. ^1]
  doAssert false, "helperCliArgs carries no --stats flag"

suite "an action id used as its RunQuota stats key":
  # The defect these cases guard: the key was the action id, unbounded, so
  # RunQuota cut two ids sharing their first 64 bytes to one key.

  test "the two ids share their first 64 bytes":
    # Anti-vacuity: without the bound, RunQuota would record one key.
    check FirstId[0 ..< MaxCommandStatsIdBytes] ==
      SecondId[0 ..< MaxCommandStatsIdBytes]
    check keyLeaseRequestRecords(FirstId) == keyLeaseRequestRecords(SecondId)

  test "two offered actions keep two keys":
    let first = keyOfferRecords(actionRequest(FirstId))
    let second = keyOfferRecords(actionRequest(SecondId))
    checkpoint(first & " / " & second)
    check first != second
    check first.len <= MaxCommandStatsIdBytes
    check second.len <= MaxCommandStatsIdBytes
    # Still readable: the key starts with the id.
    check first.startsWith(SharedPath[0 ..< 40])

  test "two sub-leased actions keep two keys":
    let first = keySubLeaseRecords(actionRequest(FirstId))
    let second = keySubLeaseRecords(actionRequest(SecondId))
    check first != second
    check first.len <= MaxCommandStatsIdBytes
    check second.len <= MaxCommandStatsIdBytes

  test "the key is the one bounded key every path sends":
    # The offer, the sub-lease and the helper agree, so one action keeps one
    # history whichever way it was launched.
    for id in [FirstId, SecondId]:
      let request = actionRequest(id)
      check keyOfferRecords(request) == boundedCommandStatsKey(id)
      check keySubLeaseRecords(request) == boundedCommandStatsKey(id)
      check helperStatsArg(request) == boundedCommandStatsKey(id)
      check keyLeaseRequestRecords(helperStatsArg(request)) ==
        boundedCommandStatsKey(id)

  test "a key a recipe declares itself is bounded too":
    let request = ReproResourceRequest(label: "pkg.target",
      commandStatsId: "recipe-declared/" & repeat('k', 60) & "/variant-a")
    let other = ReproResourceRequest(label: "pkg.target",
      commandStatsId: "recipe-declared/" & repeat('k', 60) & "/variant-b")
    check keyOfferRecords(request) != keyOfferRecords(other)
    check keyOfferRecords(request).len == MaxCommandStatsIdBytes

  test "a key that fits is kept verbatim":
    # The bound reprobuild applies is RunQuota's own.
    check MaxCommandStatsKeyBytes == MaxCommandStatsIdBytes
    let fits = "pkg." & repeat('t', MaxCommandStatsIdBytes - 4)
    check fits.len == MaxCommandStatsIdBytes
    check keyOfferRecords(actionRequest(fits)) == fits
    check keyOfferRecords(actionRequest("pkg.target.compile")) ==
      "pkg.target.compile"
    check helperStatsArg(actionRequest("pkg.target.compile")) ==
      "pkg.target.compile"

  test "a memory-cap breach names the key RunQuota holds":
    # Its remedy, ``runquota expect-growth <id>``, must name a key RunQuota
    # has, not the over-long action id it never saw.
    const MiB = 1024'u64 * 1024'u64
    let grant = GrantMemoryCap(known: true, capBytes: 2048'u64 * MiB,
      basis: mcbLearned, previousMaxBytes: 1024'u64 * MiB,
      factorMilli: 2000'u32, budgetBytes: 16384'u64 * MiB)
    let killed = FinishMemoryCap(present: true, capBytes: 2048'u64 * MiB,
      basis: mcbLearned, treePeakBytes: 2048'u64 * MiB, peakSource: mpsCgroup)
    let report = actionMemoryCapReport(FirstId, FirstId, grant, killed,
      killed = true)
    checkpoint(report)
    check ("runquota expect-growth " & boundedCommandStatsKey(FirstId) &
      " --to") in report
    check ("(command id " & boundedCommandStatsKey(FirstId) & ")") in report
