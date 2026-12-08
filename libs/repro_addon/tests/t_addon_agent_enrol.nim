## `repro system addon agent-enrol` gives a host bootstrapped without the
## deploy agent's units the objects a bootstrap with `--target` would have
## given it, in one switch, inheriting the engine agent's sequence floor
## (ReproOS-Add-On-Mode.md §6.2, §9.1; §13 decision 210, mirroring decision
## 44's `evidence-enrol`; closes deviations D2 and D8 on rpi2).
##
## * the switch's own profile is generation 0's plus `agent.conf`, the A8
##   split units (`repro-agent-apply`, `repro-agent-fetch`) and the fetch
##   timer, rendered by the same renderer bootstrap uses, the units running
##   generation 0's engine; it is a stored-target switch, ledgering the
##   files prefix of their bodies;
## * the floor is inherited from the engine agent's state: in place when
##   the split agent keeps it in the same directory, written first when it
##   keeps it elsewhere;
## * a missing, empty or corrupt floor refuses, and so does a downgrade (an
##   add-on generation committed from a higher sequence, or a higher floor
##   in the add-on agent's own directory) -- each with nothing written and
##   no switch;
## * a re-run with the same configuration does nothing; one with another
##   configuration refuses;
## * on a host that ships evidence the egress observer comes too, and
##   `evidence.conf`'s tick interval is the agent's.
##
## MOCK JUSTIFICATION. The switch (`runAddonApply`, which needs root and
## systemd) and the store realisation are injected: the test records the
## options the switch would run with and realises the bodies into a
## temporary directory. Everything decided before them -- the own profile,
## the floor, the refusals -- runs as in production on real files.

import std/[os, strutils, tempfiles, unittest]

import repro_deploy_agent
import repro_addon/addon_apply
import repro_addon/agent_enrol
import repro_addon/fingerprint
import repro_addon/generation0
import repro_addon/ledger
import repro_addon/own_profile

let dir = createTempDir("t_addon_agent_enrol_", "")
putEnv("REPRO_HOST_APPLY_LOCK", dir / "host-apply.lock")
const ReproExe = "/repro/store/0123456789abcdef-repro-0.2.40/bin/repro"
const Target = "rpi2"
const Source = "http://10.100.0.1:8080/manifests/rpi2.json"

proc gen0Own(evidence = false): string =
  ## Generation 0 as a host bootstrapped without the agent stores it: the
  ## caches, the target and the re-assertion running the store binary.
  var objects = @[
    OwnObject(kind: ookEtcFile, path: CachesConfPath, content: "caches\n"),
    OwnObject(kind: ookUnit, unit: ReassertUnit, path: unitPath(ReassertUnit),
      content: reassertUnit(ReproExe), enabled: true)]
  if evidence:
    objects.add(OwnObject(kind: ookEtcFile, path: EvidenceConfPath,
      content: "sink = 10.0.0.9:7443\nsink-host = abc\n" &
        "heartbeat-interval = 300\ntick-interval = 0\n"))
  let files = dir / "gen0-files"
  createDir(files)
  for o in objects:
    if o.kind == ookEtcFile: writeFile(files / contentFileName(o), o.content)
  renderOwnProfile(objects, files)

proc host(name: string; evidence = false; floor = "10\n";
          committed = 0'u64): AgentEnrolOptions =
  ## An add-on state directory with generation 0 and the engine agent's
  ## floor for ``Target``.
  let state = dir / name / "system"
  createDir(state / "addon")
  writeLedger(ledgerCopyPath(state), Ledger(generation: "gen0"))
  writeFile(ownProfilePath(state), gen0Own(evidence))
  if committed > 0:
    createDir(state / "generations" / "genX")
    writeFile(state / "generations" / "genX" / AgentSequenceFileName,
              $committed & "\n")
  let engine = dir / name / "agent-state"
  createDir(engine / "deploy-agent")
  if floor != "<none>":
    writeFile(engine / "deploy-agent" / (Target & ".seq"), floor)
  AgentEnrolOptions(stateDir: state, target: Target, sources: @[Source],
    cacheUrl: "http://10.100.0.1:8081", engineAgentState: engine,
    addonAgentState: engine, pollIntervalSec: 300)

type Recorder = ref object
  calls: int
  opts: AddonApplyOptions

proc recorder(r: Recorder): AgentApplyFn =
  result = proc (o: AddonApplyOptions): AddonApplyResult =
    inc r.calls
    r.opts = o
    result.generationId = "genE"

proc realiser(name: string): FilesRealiser =
  let prefix = dir / name / "prefix"
  result = proc (files: seq[tuple[name, content: string]]):
      tuple[path, idHex, digest: string] =
    createDir(prefix)
    for f in files: writeFile(prefix / f.name, f.content)
    (prefix, "ab".repeat(16), "tree-v2:" & "cd".repeat(32))

suite "agent-enrol re-renders generation 0 with the split agent":
  test "agent.conf, the split units and the timer, in one stored-target switch":
    let o = host("basic")
    let rec = Recorder()
    let r = runAgentEnrol(o, recorder(rec), realiser("basic"))
    check rec.calls == 1
    check r.generationId == "genE" and r.floor == 10 and not r.floorWritten
    check not r.observed
    let own = rec.opts.ownProfileText
    check rec.opts.storedTarget and rec.opts.purpose == "agent-enrol"
    check own.startsWith(gen0Own())           # generation 0's objects stay
    for u in [AgentApplyUnit, AgentFetchUnit, AgentFetchTimer]:
      check unitContentOf(own, u).len > 0
    check ReproExe in unitContentOf(own, AgentApplyUnit)
    check ReproExe in unitContentOf(own, AgentFetchUnit)
    let conf = fileBlockSourceOf(own, AgentConfPath)
    check conf.startsWith(dir / "basic" / "prefix" / "")
    check readFile(conf) == "# Reprobuild add-on: the deploy agent's target " &
      "and manifest sources.\ntarget = rpi2\nsource = " & Source & "\n"
    check "OnUnitActiveSec=" in unitContentOf(own, AgentFetchTimer)
    check "enabled = true" in own[own.find("name = \"" & AgentFetchTimer) .. ^1]
    check rec.opts.bootstrapEntries.len == 1
    check rec.opts.bootstrapEntries[0].class == lcStorePrefix
    # The same units bootstrap would render for these inputs.
    let fetch = unitContentOf(own, AgentFetchUnit)
    check "IPAddressAllow=10.100.0.1" in fetch

  test "the floor kept elsewhere is written there before the switch":
    var o = host("elsewhere")
    o.addonAgentState = dir / "elsewhere" / "addon-agent"
    let rec = Recorder()
    let r = runAgentEnrol(o, recorder(rec), realiser("elsewhere"))
    check r.floorWritten and r.floor == 10
    check readLastAppliedSequence(AgentConfig(target: Target,
      stateDir: o.addonAgentState)) == 10

  test "a host that ships evidence gets the egress observer and the tick interval":
    let o = host("evidence", evidence = true)
    let rec = Recorder()
    let r = runAgentEnrol(o, recorder(rec), realiser("evidence"),
                          nft = "/usr/sbin/nft")
    check r.observed
    let own = rec.opts.ownProfileText
    check unitContentOf(own, EgressUnit).len > 0
    let conf = readFile(fileBlockSourceOf(own, EvidenceConfPath))
    check "tick-interval = " & $(300 + AgentPollRandomDelaySec) in conf
    check "heartbeat-interval = 300" in conf
    check rec.opts.bootstrapEntries[^1].class == lcNftTable

suite "the floor, refusals and re-runs":
  proc refused(o: AgentEnrolOptions; name: string): bool =
    ## Whether ``agent-enrol`` refused with nothing written: no switch, the
    ## own profile unchanged and no files prefix realised.
    let rec = Recorder()
    let own = readFile(ownProfilePath(o.stateDir))
    var raised = false
    try:
      discard runAgentEnrol(o, recorder(rec), realiser(name))
    except AgentEnrolError:
      raised = true
    raised and rec.calls == 0 and
      readFile(ownProfilePath(o.stateDir)) == own and
      not dirExists(dir / name / "prefix")

  test "a missing floor refuses":
    check refused(host("missing", floor = "<none>"), "missing")

  test "an empty or corrupt floor refuses":
    check refused(host("empty", floor = "\n"), "empty")
    check refused(host("corrupt", floor = "ten\n"), "corrupt")

  test "a floor that is a link is refused, not read through":
    # An enrolled agent's floor is a regular file it wrote by rename (G58):
    # a link to a file holding a higher sequence decides nothing.
    let o = host("linked", floor = "<none>")
    let elsewhere = dir / "linked" / "elsewhere.seq"
    writeFile(elsewhere, "99\n")
    createSymlink(elsewhere,
      o.engineAgentState / "deploy-agent" / (Target & ".seq"))
    check refused(o, "linked")

  test "a floor below a committed add-on sequence refuses (a downgrade)":
    check refused(host("downgrade", floor = "8\n", committed = 9), "downgrade")

  test "a floor below the add-on agent's own refuses (a downgrade)":
    var o = host("lower", floor = "8\n")
    o.addonAgentState = dir / "lower" / "addon-agent"
    writeLastAppliedSequence(AgentConfig(target: Target,
      stateDir: o.addonAgentState), 12)
    check refused(o, "lower")

  test "a floor equal to the committed sequence is inherited":
    let rec = Recorder()
    let r = runAgentEnrol(host("equal", floor = "9\n", committed = 9),
                          recorder(rec), realiser("equal"))
    check r.floor == 9 and rec.calls == 1

  test "a re-run with the same configuration does nothing":
    let o = host("rerun")
    let rec = Recorder()
    discard runAgentEnrol(o, recorder(rec), realiser("rerun"))
    # The switch committed: the own profile is the enrolled one.
    writeFile(ownProfilePath(o.stateDir), rec.opts.ownProfileText)
    let rec2 = Recorder()
    let again = runAgentEnrol(o, recorder(rec2), realiser("rerun2"))
    check again.alreadyEnrolled and rec2.calls == 0
    check not dirExists(dir / "rerun2" / "prefix")

  test "a re-run with another configuration refuses":
    let o = host("other")
    let rec = Recorder()
    discard runAgentEnrol(o, recorder(rec), realiser("other"))
    writeFile(ownProfilePath(o.stateDir), rec.opts.ownProfileText)
    var o2 = o
    o2.sources = @["http://10.100.0.1:8080/manifests/other.json"]
    let rec2 = Recorder()
    expect AgentEnrolError:
      discard runAgentEnrol(o2, recorder(rec2), realiser("other2"))
    check rec2.calls == 0

  test "a state directory that is not an add-on host's refuses":
    var o = host("nothost")
    removeFile(ledgerCopyPath(o.stateDir))
    let rec = Recorder()
    expect AgentEnrolError:
      discard runAgentEnrol(o, recorder(rec), realiser("nothost"))
    check rec.calls == 0

removeDir(dir)
