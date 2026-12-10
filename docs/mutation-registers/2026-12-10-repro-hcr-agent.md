# Mutation register — `libs/repro_hcr_agent` (Nim library)

**What is under test.** The observable behaviour of the in-target HCR agent
library's Nim half, as its README describes it: the framed coordinator/agent
protocol and its digest-checked payloads (`protocol.nim`, `source_digest.nim`),
the hello/helloAck negotiation and patch-lifecycle rules of a session
(`session.nim`), the coordinator helpers and their JSON report
(`coordinator.nim`, `json_view.nim`), the agent endpoint (`endpoint.nim`), the
direct-patch runtime's request admission (`runtime.nim`), the stream and
Unix-socket framing (`transport.nim`, `ipc.nim`) and the Windows
direct-versus-DLL delivery rule (`windows_debugger.nim`).

**Out of this pass, and why.** `debug_unwind.nim`, `minimal_target.nim` and
`process_target.nim` run only on macOS arm64 (their suite prints its
`UNSUPPORTED` line on Linux), `application_abi.nim` and `dispatch_table.nim`
are `importc` declarations over the C agent, and the C sources under `c/` are
measured by their own integration and end-to-end gates, not by these unit
suites. A mutant there would survive here for a reason that says nothing about
the suites.

**How the pass was run.** No mutation tool exists for Nim in this tree, so the
pass is hand-rolled: one mutant at a time, applied by exact string replacement
(the `replace` text occurs exactly once in its file), then the five
Linux-runnable unit suites below are compiled and run in this order, each
under `timeout` (600 s to compile, 120 s to run), stopping at the first red
one. A mutant is **killed** when a suite reports `[FAILED]`, exits non-zero or
times out; it **survives** when all five are green. No mutant failed to
compile. After each mutant the file is restored by copy from a backup taken
before the edit, and its SHA-256 is compared with the one recorded before the
edit; the pass stops on a mismatch. None occurred, and `git status` showed the
sources clean after both passes.

| order | suite | just target |
|---|---|---|
| 1 | `tests/unit/t_hcr_agent_protocol.nim` | `unit_hcr_agent_protocol` |
| 2 | `tests/unit/t_hcr_agent_endpoint.nim` | `unit_hcr_agent_endpoint` |
| 3 | `tests/unit/t_hcr_agent_runtime.nim` | `unit_hcr_agent_runtime` |
| 4 | `tests/unit/t_hcr_agent_ipc.nim` | `unit_hcr_agent_ipc` |
| 5 | `tests/unit/t_hcr_agent_coordinator.nim` | `unit_hcr_agent_coordinator` |

Each suite is compiled as its `just` target compiles it
(`nim c --threads:on`), with `--hints:off --warnings:off` added to keep the
logs short.

**How to re-measure one leg.** From the repository root, inside the dev shell:

```
f=libs/repro_hcr_agent/src/repro_hcr_agent/<file>
cp "$f" /tmp/leg.bak && sha256sum "$f"                       # record first
# apply the replacement below (python3 str.replace(old, new, 1), not a regex)
timeout 600 nim c -r --threads:on tests/unit/t_hcr_agent_<suite>.nim
                                                             # the named case must FAIL
cp /tmp/leg.bak "$f" && sha256sum "$f"                       # must match the first hash
```

**When and on what.** Both passes ran on 2026-12-10 in a Linux x86_64
container. `before` is `agents` at `2075be954` with the suites as they were.
`after` is the same sources with the five suites as the `test(repro_hcr_agent)`
commits that follow this register's base leave them; those commits were then
rebased onto `721b0153e`, which changes neither this module nor its suites
(it touches only the suite runner and the derived case-count artifacts).
The five suites were re-run green at the head before commit.

**Bugs found: none.** Every survivor of the first pass was an unasserted
behaviour, not a wrong one: with each mutant reverted, the case written for it
passes on the unmodified sources.


## Result

| pass | mutants | killed | survived | of which equivalent | kill rate (non-equivalent) |
|---|---|---|---|---|---|
| before | 147 | 54 | 93 | 3 | 54/144 = 37.5% |
| after | 147 | 143 | 4 | 3 | 143/144 = 99.3% |

## Every mutant

`before` and `after` are the verdicts of the pass on the base
commit and on the head commit. For a mutant the new cases kill,
the last column names the case that goes red; for one that
still survives, it says why.

| id | file | mutation | before | after | red case / disposition |
|---|---|---|---|---|---|
| S01 | `session.nim` | hello: drop support-profile check | survived | killed | `t_hcr_agent_protocol`: `a hello from an agent built for another support profile is refused` |
| S02 | `session.nim` | hello: drop hcr-agent-protocol capability check | survived | killed | `t_hcr_agent_protocol`: `a hello that does not speak hcr-agent-protocol is refused` |
| S03 | `session.nim` | hello: never refuse patchingSupported=false | survived | killed | `t_hcr_agent_protocol`: `a host that reports it cannot be patched is refused at negotiation, by its reason` |
| S04 | `session.nim` | hello: treat an absent patchingSupported as false | killed | killed | killed by the existing suite |
| S05 | `session.nim` | helloAck: drop state check | survived | killed | `t_hcr_agent_protocol`: `a helloAck before the agent's hello is refused` |
| S06 | `session.nim` | patch request: a failed patch ends the session | killed | killed | killed by the existing suite |
| S07 | `session.nim` | patch request: accepted before helloAck | survived | killed | `t_hcr_agent_protocol`: `a patch request between the hello and the helloAck is refused` |
| S08 | `session.nim` | patch request: drop profile check | survived | killed | `t_hcr_agent_protocol`: `a patch request for another support profile is refused` |
| S09 | `session.nim` | patch request: accept no changed functions | survived | killed | `t_hcr_agent_protocol`: `a patch request that changes no function is refused` |
| S10 | `session.nim` | patch request: accept a reused patchId | killed | killed | killed by the existing suite |
| S11 | `session.nim` | patch request: count not incremented | killed | killed | killed by the existing suite |
| S12 | `session.nim` | patch request: previous patch's lifecycle events carried over | killed | killed | killed by the existing suite |
| S13 | `session.nim` | requirePatchId: accept a mismatched id | killed | killed | killed by the existing suite |
| S14 | `session.nim` | patchApplied: accept old code not retained | survived | killed | `t_hcr_agent_protocol`: `a patchApplied that did not retain the old code is refused` |
| S15 | `session.nim` | patchApplied: accept before hcr/patchApplied lifecycle | survived | killed | `t_hcr_agent_protocol`: `a patchApplied before its hcr/patchApplied lifecycle event is refused` |
| S16 | `session.nim` | patchApplied: accept shared-library path on any profile | killed | killed | killed by the existing suite |
| S17 | `session.nim` | patchFailed: accept empty message | survived | killed | `t_hcr_agent_protocol`: `a patchFailed must name both its stage and its message` |
| S18 | `session.nim` | sourceChanged: accepted in any state | survived | killed | `t_hcr_agent_protocol`: `sourceChanged is refused before negotiation and while a patch is in flight` |
| S19 | `session.nim` | sourceChanged: state before reload not remembered | killed | killed | killed by the existing suite |
| S20 | `session.nim` | sourceReloadResult: accept mismatched reloadId | killed | killed | killed by the existing suite |
| S21 | `session.nim` | verifyBundleSupportProfile: accept a foreign profile | killed | killed | killed by the existing suite |
| S22 | `session.nim` | verifyBundleSupportProfile: drop empty-host check | survived | killed | `t_hcr_agent_protocol`: `replay names a host with no support profile as such, not as a mismatch` |
| S23 | `session.nim` | hostAdvertisedSourceReload always false | killed | killed | killed by the existing suite |
| S24 | `session.nim` | hello: capabilities not recorded | killed | killed | killed by the existing suite |
| S25 | `session.nim` | sourceChanged: accept a reused reloadId | killed | killed | killed by the existing suite |
| P01 | `protocol.nim` | v2: fewer refs than symbols accepted | killed | killed | killed by the existing suite |
| P02 | `protocol.nim` | v2: ref naming another symbol accepted | killed | killed | killed by the existing suite |
| P03 | `protocol.nim` | v2: local ref without TU accepted | killed | killed | killed by the existing suite |
| P04 | `protocol.nim` | v2: global ref with TU accepted | killed | killed | killed by the existing suite |
| P05 | `protocol.nim` | v2: unknown binding accepted | killed | killed | killed by the existing suite |
| P06 | `protocol.nim` | v1 request carrying refs accepted | killed | killed | killed by the existing suite |
| P07 | `protocol.nim` | hello JSON: patchingSupported never serialized | survived | killed | `t_hcr_agent_protocol`: `a host that reports it cannot be patched is refused at negotiation, by its reason` |
| P08 | `protocol.nim` | hello JSON: unsupportedReason never serialized | survived | killed | `t_hcr_agent_protocol`: `a host that reports it cannot be patched is refused at negotiation, by its reason` |
| P09 | `protocol.nim` | patch JSON: schemaId default ignores refs | survived | killed | `t_hcr_agent_protocol`: `a patch request with no schemaId is framed and parsed by what it carries` |
| P10 | `protocol.nim` | patch JSON: changedFiles dropped | survived | killed | `t_hcr_agent_protocol`: `changedFiles and changedTypes survive the wire` |
| P11 | `protocol.nim` | patch JSON: changedTypes dropped | survived | killed | `t_hcr_agent_protocol`: `changedFiles and changedTypes survive the wire` |
| P12 | `protocol.nim` | patchApplied JSON: textLeftWritable dropped | survived | killed | `t_hcr_agent_protocol`: `every reported patchApplied field survives the wire` |
| P13 | `protocol.nim` | patchApplied JSON: registrationDegraded dropped | survived | killed | `t_hcr_agent_protocol`: `every reported patchApplied field survives the wire` |
| P14 | `protocol.nim` | patchApplied JSON: registrationDiagnostic dropped | survived | killed | `t_hcr_agent_protocol`: `every reported patchApplied field survives the wire` |
| P15 | `protocol.nim` | patchApplied JSON: dispatchAddress dropped | killed | killed | killed by the existing suite |
| P16 | `protocol.nim` | patchApplied JSON: entryAddress dropped | killed | killed | killed by the existing suite |
| P17 | `protocol.nim` | patchApplied JSON: windowsEvidence dropped | survived | killed | `t_hcr_agent_protocol`: `every reported patchApplied field survives the wire` |
| P18 | `protocol.nim` | patchFailed JSON: skippedFunctions dropped | killed | killed | killed by the existing suite |
| P19 | `protocol.nim` | message JSON: protocolVersion always 1 | killed | killed | killed by the existing suite |
| P20 | `protocol.nim` | payload: digest mismatch accepted | killed | killed | killed by the existing suite |
| P21 | `protocol.nim` | payload: byteCount mismatch accepted | survived | killed | `t_hcr_agent_protocol`: `a payload whose byteCount disagrees with its bytes is refused` |
| P22 | `protocol.nim` | optionalBool: present never set | survived | killed | `t_hcr_agent_protocol`: `a host that reports it cannot be patched is refused at negotiation, by its reason` |
| P23 | `protocol.nim` | symbolRef: linkValue without 0x accepted | survived | killed | `t_hcr_agent_protocol`: `a SymbolRef linkValue that is not 0x-prefixed hex is refused` |
| P24 | `protocol.nim` | symbolRef: linkValue not parsed | killed | killed | killed by the existing suite |
| P25 | `protocol.nim` | parsePatchRequest: absent schemaId not defaulted to v1 | survived | killed | `t_hcr_agent_protocol`: `a patch request with no schemaId is framed and parsed by what it carries` |
| P26 | `protocol.nim` | codePatchEvent: present not set | killed | killed | killed by the existing suite |
| P27 | `protocol.nim` | sourceChanged: generation 2 refused (boundary) | killed | killed | killed by the existing suite |
| P28 | `protocol.nim` | sourceChanged: lineCount 0 accepted | killed | killed | killed by the existing suite |
| P29 | `protocol.nim` | sourceChanged: empty sourcePath accepted | survived | killed | `t_hcr_agent_protocol`: `a sourceChanged file is refused when it cannot be applied as sent` |
| P30 | `protocol.nim` | sourceChanged: non-string inline content accepted | survived | killed | `t_hcr_agent_protocol`: `a sourceChanged file is refused when it cannot be applied as sent` |
| P31 | `protocol.nim` | sourceChanged: path encoding with content accepted | survived | killed | `t_hcr_agent_protocol`: `a path-encoded sourceChanged file carries no content bytes` |
| P32 | `protocol.nim` | sourceChanged: empty reloadId accepted | survived | killed | `t_hcr_agent_protocol`: `a sourceChanged file is refused when it cannot be applied as sent` |
| P33 | `protocol.nim` | sourceChanged: empty changedFiles accepted | killed | killed | killed by the existing suite |
| P34 | `protocol.nim` | sourceReloadResult: empty reloadId accepted | survived | killed | `t_hcr_agent_protocol`: `a sourceReloadResult that cannot be attributed or believed is refused` |
| P35 | `protocol.nim` | sourceReloadResult: generation 1 acknowledged | killed | killed | killed by the existing suite |
| P36 | `protocol.nim` | sourceReloadResult: applied file with no lines accepted | survived | killed | `t_hcr_agent_protocol`: `a sourceReloadResult that cannot be attributed or believed is refused` |
| P37 | `protocol.nim` | sourceReloadResult: untagged appliedDigest accepted | killed | killed | killed by the existing suite |
| P38 | `protocol.nim` | sourceReloadResult: refused file without reason accepted | killed | killed | killed by the existing suite |
| P39 | `protocol.nim` | sourceReloadResult: applied with reason accepted | killed | killed | killed by the existing suite |
| P40 | `protocol.nim` | sourceReloadResult: applied with refused files accepted | survived | killed | `t_hcr_agent_protocol`: `a sourceReloadResult that cannot be attributed or believed is refused` |
| P41 | `protocol.nim` | sourceReloadResult: refused/failed without reason accepted | killed | killed | killed by the existing suite |
| P42 | `protocol.nim` | message: foreign schemaId accepted | survived | killed | `t_hcr_agent_protocol`: `a message from another schema, transport or protocol version is refused` |
| P43 | `protocol.nim` | message: foreign transportScope accepted | survived | killed | `t_hcr_agent_protocol`: `a message from another schema, transport or protocol version is refused` |
| P44 | `protocol.nim` | message: unknown protocolVersion accepted | survived | killed | `t_hcr_agent_protocol`: `a message from another schema, transport or protocol version is refused` |
| P45 | `protocol.nim` | message: source-reload kinds accepted on v1 | killed | killed | killed by the existing suite |
| P46 | `protocol.nim` | framed: Content-Length mismatch accepted | survived | killed | `t_hcr_agent_protocol`: `a frame whose Content-Length disagrees with its body is refused` |
| P47 | `protocol.nim` | bytesFromHex: odd length not refused | survived | killed | `t_hcr_agent_protocol`: `an odd-length hex payload is a protocol error` |
| P48 | `protocol.nim` | hexNibble: uppercase digits decoded wrong | survived | killed | `t_hcr_agent_protocol`: `a payload spelled in uppercase hex decodes to the same bytes` |
| P49 | `protocol.nim` | requireUint32: negative not refused | survived | killed | `t_hcr_agent_protocol`: `a sourceChanged file is refused when it cannot be applied as sent` |
| P50 | `protocol.nim` | requireStr: non-string accepted | survived | killed | `t_hcr_agent_protocol`: `a field of the wrong JSON type is refused, not defaulted` |
| P51 | `protocol.nim` | requireInt: non-integer accepted | survived | killed | `t_hcr_agent_protocol`: `a field of the wrong JSON type is refused, not defaulted` |
| P52 | `protocol.nim` | requireBool: non-bool accepted | survived | killed | `t_hcr_agent_protocol`: `a field of the wrong JSON type is refused, not defaulted` |
| P53 | `protocol.nim` | stringSeq: non-string element accepted | survived | killed | `t_hcr_agent_protocol`: `a field of the wrong JSON type is refused, not defaulted` |
| P54 | `protocol.nim` | frame: Content-Length off by one | killed | killed | killed by the existing suite |
| P55 | `protocol.nim` | symbolRefs: non-object entry accepted | survived | killed | `t_hcr_agent_protocol`: `a SymbolRef linkValue that is not 0x-prefixed hex is refused` |
| D01 | `source_digest.nim` | digestAlgorithmOf: leading colon boundary | survived | survived | equivalent: when the colon is at index 0 the original returns `""` and the mutant returns `digest[0 ..< 0]`, which is also `""` |
| D02 | `source_digest.nim` | line starts: trailing newline opens a line | killed | killed | killed by the existing suite |
| D03 | `source_digest.nim` | line starts: empty content has one line | killed | killed | killed by the existing suite |
| D04 | `source_digest.nim` | sha256: padding boundary | killed | killed | killed by the existing suite |
| D05 | `source_digest.nim` | taggedDigest: wrong separator | killed | killed | killed by the existing suite |
| D06 | `source_digest.nim` | line table digest: separator boundary | survived | killed | `t_hcr_agent_protocol`: `the line-table digest is SHA-256 over the comma-joined line starts` |
| T01 | `transport.nim` | stream line: CR not stripped | killed | killed | killed by the existing suite |
| T02 | `transport.nim` | stream header: Content-Length matched case-sensitively | killed | killed | killed by the existing suite |
| T03 | `transport.nim` | stream frame: extra headers dropped from raw frame | survived | killed | `t_hcr_agent_ipc`: `the raw frame read from a stream is the frame the peer wrote` |
| I01 | `ipc.nim` | socket line: CR not stripped | killed | killed | killed by the existing suite |
| I02 | `ipc.nim` | socket path length not checked | killed | killed | killed by the existing suite |
| I03 | `ipc.nim` | derived socket path: FNV multiply dropped | survived | killed | `t_hcr_agent_ipc`: `a derived socket path is stable, private to this user, and keyed on the whole path` |
| I04 | `ipc.nim` | private socket dir: euid dropped | survived | killed | `t_hcr_agent_ipc`: `a derived socket path is stable, private to this user, and keyed on the whole path` |
| I05 | `ipc.nim` | socket env: empty value accepted | killed | killed | killed by the existing suite |
| I06 | `ipc.nim` | listener close: socket file left behind | survived | killed | `t_hcr_agent_ipc`: `closing a listener removes its socket file` |
| I07 | `ipc.nim` | listen: stale socket file not removed | survived | killed | `t_hcr_agent_ipc`: `a stale socket file left by a crashed session is replaced on listen` |
| I08 | `ipc.nim` | peer credential check disabled | survived | survived | killed outside this pass: `tests/e2e/hcr-linux-hardening/t_integration_hcr_patch_channel_admits_only_this_users_peer.nim` (`just integration_hcr_patch_channel_admits_only_this_users_peer`) goes red, 3 OK / 2 FAILED (`the coordinator refuses an agent that runs as another user`, `an agent refuses a coordinator that runs as another user`), measured 2026-12-10 as root and 5 OK / 0 FAILED with the file restored. Killing it needs a peer that really runs as another uid, which is that test's job; no unit case is added |
| I09 | `ipc.nim` | socket frame: extra headers dropped from raw frame | survived | killed | `t_hcr_agent_ipc`: `the raw frame read from a socket is the frame the peer wrote` |
| C01 | `coordinator.nim` | coordinator: default capabilities not applied | survived | killed | `t_hcr_agent_coordinator`: `the helloAck carries the coordinator's capabilities, defaulted when none are given` |
| C02 | `coordinator.nim` | directPatchRequest: v2 schema never chosen | survived | killed | `t_hcr_agent_coordinator`: `a SymbolRef request is not sent to an agent that would resolve it by bare name` |
| C03 | `coordinator.nim` | directPatchRequest: refs not validated | survived | killed | `t_hcr_agent_coordinator`: `directPatchRequest refuses SymbolRefs that cannot name the target` |
| C04 | `coordinator.nim` | coordinator: v2 sent to an agent without the capability | survived | killed | `t_hcr_agent_coordinator`: `a SymbolRef request is not sent to an agent that would resolve it by bare name` |
| C05 | `coordinator.nim` | coordinator: patchFailed not recorded | survived | killed | `t_hcr_agent_coordinator`: `on an open session each delivery reports only its own patch's outcome` |
| C06 | `coordinator.nim` | coordinator: stale patchFailed not cleared between patches | survived | killed | `t_hcr_agent_coordinator`: `on an open session each delivery reports only its own patch's outcome` |
| C07 | `coordinator.nim` | coordinator: message ids not unique | survived | killed | `t_hcr_agent_coordinator`: `every message the coordinator issues has a distinct id` |
| C08 | `coordinator.nim` | coordinator: helloAck without profile | killed | killed | killed by the existing suite |
| C09 | `coordinator.nim` | coordinator(stream): reads one response only | killed | killed | killed by the existing suite |
| C10 | `coordinator.nim` | coordinator: stale patchApplied not cleared between patches | survived | killed | `t_hcr_agent_coordinator`: `on an open session each delivery reports only its own patch's outcome` |
| E01 | `endpoint.nim` | endpoint: default capabilities not applied | killed | killed | killed by the existing suite |
| E02 | `endpoint.nim` | withSourceReload: capability duplicated | survived | killed | `t_hcr_agent_endpoint`: `registering source-reload on a host that already lists it lists it once` |
| E03 | `endpoint.nim` | withSourceReload: nil handler accepted | killed | killed | killed by the existing suite |
| E04 | `endpoint.nim` | handleSourceChanged: unadvertised host with handler applies | survived | killed | `t_hcr_agent_endpoint`: `a handler set on a host that did not advertise source-reload is not run` |
| E05 | `endpoint.nim` | handleSourceChanged: handler error reason | survived | killed | `t_hcr_agent_endpoint`: `a handler that raises is reported as a parse-error refusal carrying its message` |
| E06 | `endpoint.nim` | refuseWholeReload: outcome refused instead of failed | killed | killed | killed by the existing suite |
| E07 | `endpoint.nim` | refuseWholeReload: per-file refusals dropped | killed | killed | killed by the existing suite |
| E08 | `endpoint.nim` | endpoint: helloAck profile not checked | survived | killed | `t_hcr_agent_endpoint`: `a helloAck for another support profile is refused and does not negotiate` |
| E09 | `endpoint.nim` | endpoint: patch request before helloAck accepted | survived | killed | `t_hcr_agent_endpoint`: `a patch request before helloAck is refused and the target is untouched` |
| E10 | `endpoint.nim` | endpoint: patch request profile not checked | survived | killed | `t_hcr_agent_endpoint`: `a patch request for another support profile is refused and the target is untouched` |
| E11 | `endpoint.nim` | endpoint: failure reported as patchApplied lifecycle | killed | killed | killed by the existing suite |
| E12 | `endpoint.nim` | endpoint: sourceChanged before helloAck accepted | survived | killed | `t_hcr_agent_endpoint`: `a sourceChanged before helloAck is refused` |
| E13 | `endpoint.nim` | session loop: one message over the limit | survived | killed | `t_hcr_agent_endpoint`: `a socket session stops after maxMessages even when more are waiting`; its check fails (3 messages consumed, not 2), then the suite blocks reading a frame that never comes and is stopped by `timeout` |
| E14 | `endpoint.nim` | lifecycle sequence not set | survived | killed | `t_hcr_agent_endpoint`: `lifecycle events are numbered in the order they were sent` |
| E15 | `endpoint.nim` | hello: agentPid not reported | survived | killed | `t_hcr_agent_endpoint`: `the hello names this process and the default capabilities` |
| E16 | `endpoint.nim` | endpoint: unexpected kind error names no kind | survived | killed | `t_hcr_agent_endpoint`: `a message only an agent sends is refused by name` |
| R01 | `runtime.nim` | runtime: own schema check dropped | survived | survived | equivalent: `validateTargetSymbolRefs`, called on the next line, refuses every schemaId other than v1, v2 and empty with the same message |
| R02 | `runtime.nim` | runtime: empty patch id accepted | survived | killed | `t_hcr_agent_runtime`: `a request with no patch id or no support profile is refused` |
| R03 | `runtime.nim` | runtime: empty support profile accepted | survived | killed | `t_hcr_agent_runtime`: `a request with no patch id or no support profile is refused` |
| R04 | `runtime.nim` | runtime: zero changed functions not refused | survived | killed | `t_hcr_agent_runtime`: `a request that changes no function is refused` |
| R05 | `runtime.nim` | runtime: debug object digest unchecked | survived | killed | `t_hcr_agent_runtime`: `every payload's digest is checked, not only the patch bytes'` |
| R06 | `runtime.nim` | runtime: empty payload accepted | survived | killed | `t_hcr_agent_runtime`: `an empty payload is refused even though its digest matches` |
| R07 | `runtime.nim` | runtime: no source generations accepted | survived | killed | `t_hcr_agent_runtime`: `a request with no source generations is refused` |
| R08 | `runtime.nim` | runtime: resolves function name, not target symbol | killed | killed | killed by the existing suite |
| R09 | `runtime.nim` | runtime: image/linkValue-qualified ref resolved by bare name | survived | killed | `t_hcr_agent_runtime`: `an image- or address-qualified global is not resolved by bare name` |
| R10 | `runtime.nim` | runtime: address 0 accepted | killed | killed | killed by the existing suite |
| R11 | `runtime.nim` | runtime: oldCodeRetained always true | survived | survived | equivalent: `applyPatchTransaction` (repro_hcr_linker) appends exactly one retained region before it returns, so `retainedRegionAddresses.len > 0` is true on every path that reaches this line |
| R12 | `runtime.nim` | runtime: generation-map digest ignores lineTableDigest | survived | killed | `t_hcr_agent_runtime`: `the source-generation digest covers every field of every entry` |
| R13 | `runtime.nim` | runtime: missing retainOldPatchRegion op accepted | survived | killed | `t_hcr_agent_runtime`: `a runtime missing its resolver or any target operation is refused`; the runtime calls the missing operation, and the suite dies with SIGSEGV |
| R14 | `runtime.nim` | runtime: unwind metadata digest unchecked | survived | killed | `t_hcr_agent_runtime`: `every payload's digest is checked, not only the patch bytes'` |
| R15 | `runtime.nim` | runtime: missing resolver accepted | survived | killed | `t_hcr_agent_runtime`: `a runtime missing its resolver or any target operation is refused`; the runtime calls the missing resolver, and the suite dies with SIGSEGV |
| J01 | `json_view.nim` | json view: direction name | survived | killed | `t_hcr_agent_coordinator`: `the coordinator report records directions, frame sizes, lifecycle and failure` |
| J02 | `json_view.nim` | json view: raw frame byte count | survived | killed | `t_hcr_agent_coordinator`: `the coordinator report records directions, frame sizes, lifecycle and failure` |
| J03 | `json_view.nim` | json view: patchFailed dropped | survived | killed | `t_hcr_agent_coordinator`: `the coordinator report records directions, frame sizes, lifecycle and failure` |
| J04 | `json_view.nim` | json view: lifecycle events dropped | survived | killed | `t_hcr_agent_coordinator`: `the coordinator report records directions, frame sizes, lifecycle and failure` |
| W01 | `windows_debugger.nim` | selection: only WinDbg counts as attached | survived | killed | `t_hcr_agent_endpoint`: `automatic mode delivers direct only when no native debugger is attached` |
| W02 | `windows_debugger.nim` | selection: direct under debugger accepted | survived | killed | `t_hcr_agent_endpoint`: `explicit direct mode under any native debugger is refused by name` |
| W03 | `windows_debugger.nim` | selection: automatic under debugger stays direct | survived | killed | `t_hcr_agent_endpoint`: `automatic mode delivers direct only when no native debugger is attached` |
| W04 | `windows_debugger.nim` | selection: explicit shared-library mode delivers direct | survived | killed | `t_hcr_agent_endpoint`: `explicit shared-library mode always delivers the DLL` |

## The mutants, exactly

Each entry is `(id, file, replace, with, description)`. `file` is
relative to `libs/repro_hcr_agent/src/repro_hcr_agent/`; `replace`
occurs exactly once in it at the base commit, and is replaced once.

```python
MUTANTS = [
  ('S01', 'session.nim', 'if message.hello.supportProfile != session.supportProfile:', 'if false:', 'hello: drop support-profile check'),
  ('S02', 'session.nim', 'if not message.hello.capabilities.containsValue("hcr-agent-protocol"):', 'if false:', 'hello: drop hcr-agent-protocol capability check'),
  ('S03', 'session.nim', 'if message.hello.patchingSupportedReported and', 'if false and', 'hello: never refuse patchingSupported=false'),
  ('S04', 'session.nim', 'if message.hello.patchingSupportedReported and', 'if true and', 'hello: treat an absent patchingSupported as false'),
  ('S05', 'session.nim', 'session.requireState(hssAgentHelloReceived, "coordinator helloAck")', 'discard', 'helloAck: drop state check'),
  ('S06', 'session.nim', 'if session.state notin {hssNegotiated, hssPatchFinished, hssFailed}:', 'if session.state notin {hssNegotiated, hssPatchFinished}:', 'patch request: a failed patch ends the session'),
  ('S07', 'session.nim', 'if session.state notin {hssNegotiated, hssPatchFinished, hssFailed}:', 'if session.state notin {hssAgentHelloReceived, hssNegotiated, hssPatchFinished, hssFailed}:', 'patch request: accepted before helloAck'),
  ('S08', 'session.nim', 'if request.supportProfile != session.supportProfile:', 'if false:', 'patch request: drop profile check'),
  ('S09', 'session.nim', 'if request.changedFunctions.len == 0:\n    raise newException(ValueError, "patch request has no changed functions")', 'if false:\n    raise newException(ValueError, "patch request has no changed functions")', 'patch request: accept no changed functions'),
  ('S10', 'session.nim', 'if session.seenPatchIds.containsValue(request.patchId):', 'if false:', 'patch request: accept a reused patchId'),
  ('S11', 'session.nim', 'session.patchesRequested.inc', 'discard', 'patch request: count not incremented'),
  ('S12', 'session.nim', 'session.lifecycleEvents.setLen(0)', 'discard', "patch request: previous patch's lifecycle events carried over"),
  ('S13', 'session.nim', 'if session.activePatchId.len > 0 and patchId != session.activePatchId:', 'if false:', 'requirePatchId: accept a mismatched id'),
  ('S14', 'session.nim', 'if not applied.oldCodeRetained:', 'if false:', 'patchApplied: accept old code not retained'),
  ('S15', 'session.nim', 'if not session.lifecycleEvents.containsValue("hcr/patchApplied"):', 'if false:', 'patchApplied: accept before hcr/patchApplied lifecycle'),
  ('S16', 'session.nim', 'session.supportProfile != HcrWindowsX86_64DirectSupportProfile', 'false', 'patchApplied: accept shared-library path on any profile'),
  ('S17', 'session.nim', 'if failure.stage.len == 0 or failure.message.len == 0:', 'if failure.stage.len == 0:', 'patchFailed: accept empty message'),
  ('S18', 'session.nim', 'if session.state notin {hssNegotiated, hssPatchFinished}:', 'if false:', 'sourceChanged: accepted in any state'),
  ('S19', 'session.nim', 'session.stateBeforeSourceReload = session.state', 'discard', 'sourceChanged: state before reload not remembered'),
  ('S20', 'session.nim', 'if reloadResult.reloadId != session.activeReloadId:', 'if false:', 'sourceReloadResult: accept mismatched reloadId'),
  ('S21', 'session.nim', 'if bundleProfile != hostProfile:', 'if false:', 'verifyBundleSupportProfile: accept a foreign profile'),
  ('S22', 'session.nim', 'if hostProfile.len == 0:', 'if false:', 'verifyBundleSupportProfile: drop empty-host check'),
  ('S23', 'session.nim', 'session.agentCapabilities.containsValue(HcrSourceReloadCapability)', 'false', 'hostAdvertisedSourceReload always false'),
  ('S24', 'session.nim', 'session.agentCapabilities = message.hello.capabilities', 'discard', 'hello: capabilities not recorded'),
  ('S25', 'session.nim', 'if session.seenReloadIds.containsValue(changed.reloadId):', 'if false:', 'sourceChanged: accept a reused reloadId'),
  ('P01', 'protocol.nim', 'request.targetSymbolRefs.len != request.targetSymbols.len:', 'request.targetSymbolRefs.len > request.targetSymbols.len:', 'v2: fewer refs than symbols accepted'),
  ('P02', 'protocol.nim', 'if item.symbolName.len == 0 or item.symbolName != request.targetSymbols[i]:', 'if item.symbolName.len == 0:', 'v2: ref naming another symbol accepted'),
  ('P03', 'protocol.nim', '      if item.translationUnit.len == 0:\n        raise newException(ValueError,\n          "target-ref-unqualified-local', '      if false:\n        raise newException(ValueError,\n          "target-ref-unqualified-local', 'v2: local ref without TU accepted'),
  ('P04', 'protocol.nim', '      if item.translationUnit.len > 0:\n', '      if false:\n', 'v2: global ref with TU accepted'),
  ('P05', 'protocol.nim', '    else:\n      raise newException(ValueError,\n        "targetSymbolRefs[" & $i & "] has unknown binding', '    else:\n      if false: raise newException(ValueError,\n        "targetSymbolRefs[" & $i & "] has unknown binding', 'v2: unknown binding accepted'),
  ('P06', 'protocol.nim', '    if request.targetSymbolRefs.len > 0:\n      raise newException(ValueError,\n        "patch request " & HcrPatchRequestSchemaIdV1 &', '    if false:\n      raise newException(ValueError,\n        "patch request " & HcrPatchRequestSchemaIdV1 &', 'v1 request carrying refs accepted'),
  ('P07', 'protocol.nim', '  if value.patchingSupportedReported:\n', '  if false:\n', 'hello JSON: patchingSupported never serialized'),
  ('P08', 'protocol.nim', 'if not value.patchingSupported and value.unsupportedReason.len > 0:', 'if false:', 'hello JSON: unsupportedReason never serialized'),
  ('P09', 'protocol.nim', 'elif request.targetSymbolRefs.len > 0: HcrPatchRequestSchemaId', 'elif false: HcrPatchRequestSchemaId', 'patch JSON: schemaId default ignores refs'),
  ('P10', 'protocol.nim', '  result["changedFiles"] = stringArray(request.changedFiles)', '  discard', 'patch JSON: changedFiles dropped'),
  ('P11', 'protocol.nim', '    layoutChanges.add typeLayoutChangeJson(entry)', '    discard entry', 'patch JSON: changedTypes dropped'),
  ('P12', 'protocol.nim', '  if value.textLeftWritableReported:\n', '  if false:\n', 'patchApplied JSON: textLeftWritable dropped'),
  ('P13', 'protocol.nim', '  if value.registrationDegradedReported:\n', '  if false:\n', 'patchApplied JSON: registrationDegraded dropped'),
  ('P14', 'protocol.nim', 'if value.registrationDegraded and value.registrationDiagnostic.len > 0:', 'if false:', 'patchApplied JSON: registrationDiagnostic dropped'),
  ('P15', 'protocol.nim', '  if value.dispatchAddress.len > 0:\n', '  if false:\n', 'patchApplied JSON: dispatchAddress dropped'),
  ('P16', 'protocol.nim', '  if value.entryAddress.len > 0:\n', '  if false:\n', 'patchApplied JSON: entryAddress dropped'),
  ('P17', 'protocol.nim', '  if value.windowsEvidence.present:\n', '  if false:\n', 'patchApplied JSON: windowsEvidence dropped'),
  ('P18', 'protocol.nim', '    "message": value.message\n  }\n  if value.skippedFunctions.len > 0:\n', '    "message": value.message\n  }\n  if false:\n', 'patchFailed JSON: skippedFunctions dropped'),
  ('P19', 'protocol.nim', 'if message.protocolVersion == 0: HcrAgentProtocolVersion else: message.protocolVersion', 'HcrAgentProtocolVersion', 'message JSON: protocolVersion always 1'),
  ('P20', 'protocol.nim', '  if result.digest != byteDigest(result.bytes):\n', '  if false:\n', 'payload: digest mismatch accepted'),
  ('P21', 'protocol.nim', '  if value.hasKey("byteCount") and value["byteCount"].kind == JInt and', '  if false and value["byteCount"].kind == JInt and', 'payload: byteCount mismatch accepted'),
  ('P22', 'protocol.nim', '  present = true\n', '  present = false\n', 'optionalBool: present never set'),
  ('P23', 'protocol.nim', 'if not linkText.startsWith("0x") or linkText.len == 2:', 'if linkText.len == 2:', 'symbolRef: linkValue without 0x accepted'),
  ('P24', 'protocol.nim', 'linkValue = fromHex[uint64](linkText[2 .. ^1])', "linkValue = 0'u64", 'symbolRef: linkValue not parsed'),
  ('P25', 'protocol.nim', '  if result.schemaId.len == 0:\n', '  if false:\n', 'parsePatchRequest: absent schemaId not defaulted to v1'),
  ('P26', 'protocol.nim', '    present: true,\n    recorded:', '    present: false,\n    recorded:', 'codePatchEvent: present not set'),
  ('P27', 'protocol.nim', '  if result.generation < HcrSourceChangedFirstGeneration:', '  if result.generation <= HcrSourceChangedFirstGeneration:', 'sourceChanged: generation 2 refused (boundary)'),
  ('P28', 'protocol.nim', '  if result.lineCount == 0:', '  if false:', 'sourceChanged: lineCount 0 accepted'),
  ('P29', 'protocol.nim', '  if result.sourcePath.len == 0:\n    raise newException(ValueError, "sourceChanged file has empty sourcePath")', '  if false:\n    raise newException(ValueError, "sourceChanged file has empty sourcePath")', 'sourceChanged: empty sourcePath accepted'),
  ('P30', 'protocol.nim', 'if not node.hasKey("content") or node["content"].kind != JString:', 'if not node.hasKey("content"):', 'sourceChanged: non-string inline content accepted'),
  ('P31', 'protocol.nim', '    if node.hasKey("content") and node["content"].kind == JString and', '    if false and node["content"].kind == JString and', 'sourceChanged: path encoding with content accepted'),
  ('P32', 'protocol.nim', '  if result.reloadId.len == 0:\n    raise newException(ValueError, "sourceChanged has empty reloadId")', '  if false:\n    raise newException(ValueError, "sourceChanged has empty reloadId")', 'sourceChanged: empty reloadId accepted'),
  ('P33', 'protocol.nim', '  if files.len == 0:\n', '  if false:\n', 'sourceChanged: empty changedFiles accepted'),
  ('P34', 'protocol.nim', '  if result.reloadId.len == 0:\n    raise newException(ValueError, "sourceReloadResult has empty reloadId")', '  if false:\n    raise newException(ValueError, "sourceReloadResult has empty reloadId")', 'sourceReloadResult: empty reloadId accepted'),
  ('P35', 'protocol.nim', '    if file.generation < HcrSourceChangedFirstGeneration:', '    if false:', 'sourceReloadResult: generation 1 acknowledged'),
  ('P36', 'protocol.nim', '    if file.appliedLineCount == 0:', '    if false:', 'sourceReloadResult: applied file with no lines accepted'),
  ('P37', 'protocol.nim', '    if digestAlgorithmOf(file.appliedDigest).len == 0:', '    if false:', 'sourceReloadResult: untagged appliedDigest accepted'),
  ('P38', 'protocol.nim', '    if file.reason.len == 0:\n', '    if false:\n', 'sourceReloadResult: refused file without reason accepted'),
  ('P39', 'protocol.nim', '    if result.reason.len != 0:\n', '    if false:\n', 'sourceReloadResult: applied with reason accepted'),
  ('P40', 'protocol.nim', '    if result.refusedFiles.len != 0:\n', '    if false:\n', 'sourceReloadResult: applied with refused files accepted'),
  ('P41', 'protocol.nim', '  of hsroRefused, hsroFailed:\n    if result.reason.len == 0:', '  of hsroRefused, hsroFailed:\n    if false:', 'sourceReloadResult: refused/failed without reason accepted'),
  ('P42', 'protocol.nim', '  if schemaId != HcrAgentProtocolSchemaId:', '  if false:', 'message: foreign schemaId accepted'),
  ('P43', 'protocol.nim', '  if transportScope != HcrAgentTransportScope:', '  if false:', 'message: foreign transportScope accepted'),
  ('P44', 'protocol.nim', '  if protocolVersion != HcrAgentProtocolVersion and', '  if false and', 'message: unknown protocolVersion accepted'),
  ('P45', 'protocol.nim', '  if kind.requiresSourceReloadWire() and', '  if false and', 'message: source-reload kinds accepted on v1'),
  ('P46', 'protocol.nim', '  if length != body.len:', '  if false:', 'framed: Content-Length mismatch accepted'),
  ('P47', 'protocol.nim', '  if (hex.len mod 2) != 0:', '  if false:', 'bytesFromHex: odd length not refused'),
  ('P48', 'protocol.nim', "of 'A' .. 'F': byte(ord(ch) - ord('A') + 10)", "of 'A' .. 'F': byte(ord(ch) - ord('A'))", 'hexNibble: uppercase digits decoded wrong'),
  ('P49', 'protocol.nim', '  if value < 0:\n    raise newException(ValueError, "JSON field is negative: " & field)\n  uint32(value)', '  if false:\n    raise newException(ValueError, "JSON field is negative: " & field)\n  uint32(value)', 'requireUint32: negative not refused'),
  ('P50', 'protocol.nim', '  if value.kind != JString:\n    raise newException(ValueError, "JSON field is not a string: " & field)', '  if false:\n    raise newException(ValueError, "JSON field is not a string: " & field)', 'requireStr: non-string accepted'),
  ('P51', 'protocol.nim', '  if value.kind != JInt:\n    raise newException(ValueError, "JSON field is not an integer: " & field)\n  value.getInt()', '  if false:\n    raise newException(ValueError, "JSON field is not an integer: " & field)\n  value.getInt()', 'requireInt: non-integer accepted'),
  ('P52', 'protocol.nim', '  if value.kind != JBool:\n    raise newException(ValueError, "JSON field is not a bool: " & field)\n  value.getBool()\n\nproc optionalBool', '  if false:\n    raise newException(ValueError, "JSON field is not a bool: " & field)\n  value.getBool()\n\nproc optionalBool', 'requireBool: non-bool accepted'),
  ('P53', 'protocol.nim', '    if value.kind != JString:\n      raise newException(ValueError, "JSON array contains non-string', '    if false:\n      raise newException(ValueError, "JSON array contains non-string', 'stringSeq: non-string element accepted'),
  ('P54', 'protocol.nim', '  "Content-Length: " & $body.len & "\\r\\n\\r\\n" & body', '  "Content-Length: " & $(body.len + 1) & "\\r\\n\\r\\n" & body', 'frame: Content-Length off by one'),
  ('P55', 'protocol.nim', '    if value.kind != JObject:\n      raise newException(ValueError, "targetSymbolRefs entry is not an object")', '    if false:\n      raise newException(ValueError, "targetSymbolRefs entry is not an object")', 'symbolRefs: non-object entry accepted'),
  ('D01', 'source_digest.nim', 'if colon <= 0: "" else: digest[0 ..< colon]', 'if colon < 0: "" else: digest[0 ..< colon]', 'digestAlgorithmOf: leading colon boundary'),
  ('D02', 'source_digest.nim', "if content[i] == byte('\\n') and i + 1 < content.len:", "if content[i] == byte('\\n') and i + 1 <= content.len:", 'line starts: trailing newline opens a line'),
  ('D03', 'source_digest.nim', '  if content.len == 0:\n    return @[]', '  if false:\n    return @[]', 'line starts: empty content has one line'),
  ('D04', 'source_digest.nim', '  while ((state.bufferLen + tailLen) mod 64) != 56:', '  while ((state.bufferLen + tailLen) mod 64) != 48:', 'sha256: padding boundary'),
  ('D05', 'source_digest.nim', '  HcrSourceDigestAlgorithm & ":" & hex', '  HcrSourceDigestAlgorithm & "-" & hex', 'taggedDigest: wrong separator'),
  ('D06', 'source_digest.nim', '    if index > 0:\n      text.add ","', '    if index > 1:\n      text.add ","', 'line table digest: separator boundary'),
  ('T01', 'transport.nim', "      if result.len > 0 and result[^1] == '\\r':", '      if false:', 'stream line: CR not stripped'),
  ('T02', 'transport.nim', '  if not line.toLowerAscii().startsWith(prefix):', '  if not line.startsWith(prefix):', 'stream header: Content-Length matched case-sensitively'),
  ('T03', 'transport.nim', '    headers.add line\n', '    discard line\n', 'stream frame: extra headers dropped from raw frame'),
  ('I01', 'ipc.nim', "    let ch = chunk[0]\n    if ch == '\\n':\n      if result.len > 0 and result[^1] == '\\r':", "    let ch = chunk[0]\n    if ch == '\\n':\n      if false:", 'socket line: CR not stripped'),
  ('I02', 'ipc.nim', '    if not unixSocketPathFits(path):', '    if false:', 'socket path length not checked'),
  ('I03', 'ipc.nim', "      h = (h xor uint64(ord(ch))) * 1099511628211'u64", '      h = h xor uint64(ord(ch))', 'derived socket path: FNV multiply dropped'),
  ('I04', 'ipc.nim', '    tempRoot / ("repro-hcr-" & $int(geteuid()))', '    tempRoot / "repro-hcr-"', 'private socket dir: euid dropped'),
  ('I05', 'ipc.nim', '  if result.len == 0:\n    raise newException(ValueError,\n      ReproHcrAgentSocketEnv', '  if false:\n    raise newException(ValueError,\n      ReproHcrAgentSocketEnv', 'socket env: empty value accepted'),
  ('I06', 'ipc.nim', '  if listener.path.len > 0:\n', '  if false:\n', 'listener close: socket file left behind'),
  ('I07', 'ipc.nim', '    if removeExisting:\n', '    if false:\n', 'listen: stale socket file not removed'),
  ('I08', 'ipc.nim', '    if reason.len == 0 and peerUid == me:', '    if true:', 'peer credential check disabled'),
  ('I09', 'ipc.nim', '    let line = connection.socket.recvLine()\n    if line.len == 0:\n      break\n    headers.add line\n', '    let line = connection.socket.recvLine()\n    if line.len == 0:\n      break\n    discard line\n', 'socket frame: extra headers dropped from raw frame'),
  ('C01', 'coordinator.nim', '  if capabilities.len == 0:\n    result.capabilities = @DefaultCoordinatorCapabilities', '  if false:\n    result.capabilities = @DefaultCoordinatorCapabilities', 'coordinator: default capabilities not applied'),
  ('C02', 'coordinator.nim', '(if targetSymbolRefs.len > 0: HcrPatchRequestSchemaId', '(if false: HcrPatchRequestSchemaId', 'directPatchRequest: v2 schema never chosen'),
  ('C03', 'coordinator.nim', '  result.validateTargetSymbolRefs()', '  discard', 'directPatchRequest: refs not validated'),
  ('C04', 'coordinator.nim', '  if request.targetSymbolRefs.len > 0 and\n      HcrPatchTargetSymbolRefsCapability notin', '  if false and\n      HcrPatchTargetSymbolRefsCapability notin', 'coordinator: v2 sent to an agent without the capability'),
  ('C05', 'coordinator.nim', '    client.patchFailed = some(message.patchFailed)', '    discard', 'coordinator: patchFailed not recorded'),
  ('C06', 'coordinator.nim', '  client.patchFailed = none(HcrPatchFailed)\n  client.sendCoordinatorMessage(\n    connection, client.coordinatorPatchRequestMessage(request))\n\n', '  client.sendCoordinatorMessage(\n    connection, client.coordinatorPatchRequestMessage(request))\n\n', 'coordinator: stale patchFailed not cleared between patches'),
  ('C07', 'coordinator.nim', '  client.nextMessageSequence.inc', '  discard', 'coordinator: message ids not unique'),
  ('C08', 'coordinator.nim', '      supportProfile: client.supportProfile,\n      agentPid: 0,', '      supportProfile: "",\n      agentPid: 0,', 'coordinator: helloAck without profile'),
  ('C09', 'coordinator.nim', '  while client.session.state == hssPatchRequested:\n    discard client.receiveAgentMessage(agentToCoordinator)', '  if client.session.state == hssPatchRequested:\n    discard client.receiveAgentMessage(agentToCoordinator)', 'coordinator(stream): reads one response only'),
  ('C10', 'coordinator.nim', '  client.patchApplied = none(HcrPatchApplied)\n  client.patchFailed', '  client.patchFailed', 'coordinator: stale patchApplied not cleared between patches'),
  ('E01', 'endpoint.nim', '  if capabilities.len == 0:\n    result.capabilities = @DefaultAgentCapabilities', '  if false:\n    result.capabilities = @DefaultAgentCapabilities', 'endpoint: default capabilities not applied'),
  ('E02', 'endpoint.nim', '  if HcrSourceReloadCapability notin endpoint.capabilities:', '  if true:', 'withSourceReload: capability duplicated'),
  ('E03', 'endpoint.nim', '  if handler.isNil:', '  if false:', 'withSourceReload: nil handler accepted'),
  ('E04', 'endpoint.nim', '  if not endpoint.advertisesSourceReload() or endpoint.sourceReload.isNil:', '  if endpoint.sourceReload.isNil:', 'handleSourceChanged: unadvertised host with handler applies'),
  ('E05', 'endpoint.nim', '    refuseWholeReload(changed, HcrReloadReasonParseError, err.msg)', '    refuseWholeReload(changed, HcrReloadReasonWriterRefused, err.msg)', 'handleSourceChanged: handler error reason'),
  ('E06', 'endpoint.nim', '    outcome: hsroFailed,', '    outcome: hsroRefused,', 'refuseWholeReload: outcome refused instead of failed'),
  ('E07', 'endpoint.nim', '  for file in changed.changedFiles:\n    result.refusedFiles.add', '  for file in changed.changedFiles[0 ..< 0]:\n    result.refusedFiles.add', 'refuseWholeReload: per-file refusals dropped'),
  ('E08', 'endpoint.nim', '    endpoint.requireSupportProfile(message.hello.supportProfile,\n      "coordinator helloAck")', '    discard', 'endpoint: helloAck profile not checked'),
  ('E09', 'endpoint.nim', '    if not endpoint.negotiated:\n      raise newException(ValueError,\n        "HCR agent received patch request before helloAck")', '    if false:\n      raise newException(ValueError,\n        "HCR agent received patch request before helloAck")', 'endpoint: patch request before helloAck accepted'),
  ('E10', 'endpoint.nim', '    endpoint.requireSupportProfile(message.patchRequest.supportProfile,\n      "patch request")', '    discard', 'endpoint: patch request profile not checked'),
  ('E11', 'endpoint.nim', '        message.patchRequest.patchId, "hcr/patchFailed")', '        message.patchRequest.patchId, "hcr/patchApplied")', 'endpoint: failure reported as patchApplied lifecycle'),
  ('E12', 'endpoint.nim', '    if not endpoint.negotiated:\n      raise newException(ValueError,\n        "HCR agent received sourceChanged before helloAck")', '    if false:\n      raise newException(ValueError,\n        "HCR agent received sourceChanged before helloAck")', 'endpoint: sourceChanged before helloAck accepted'),
  ('E13', 'endpoint.nim', '  while maxMessages == 0 or result < maxMessages:', '  while maxMessages == 0 or result <= maxMessages:', 'session loop: one message over the limit'),
  ('E14', 'endpoint.nim', '      sequence: endpoint.nextSequence))', '      sequence: 0))', 'lifecycle sequence not set'),
  ('E15', 'endpoint.nim', '      agentPid: endpoint.agentPid,', '      agentPid: 0,', 'hello: agentPid not reported'),
  ('E16', 'endpoint.nim', '    message.kind.kindName)', '    "")', 'endpoint: unexpected kind error names no kind'),
  ('R01', 'runtime.nim', '  if request.schemaId.len > 0 and request.schemaId != HcrPatchRequestSchemaId and', '  if false and request.schemaId != HcrPatchRequestSchemaId and', 'runtime: own schema check dropped'),
  ('R02', 'runtime.nim', '  if request.patchId.len == 0:\n    raise newException(ValueError, "HCR patch request has empty patch id")', '  if false:\n    raise newException(ValueError, "HCR patch request has empty patch id")', 'runtime: empty patch id accepted'),
  ('R03', 'runtime.nim', '  if request.supportProfile.len == 0:', '  if false:', 'runtime: empty support profile accepted'),
  ('R04', 'runtime.nim', '  if request.changedFunctions.len != 1:', '  if request.changedFunctions.len > 1:', 'runtime: zero changed functions not refused'),
  ('R05', 'runtime.nim', '  requirePayloadDigest("debugObjectPayload", request.debugObjectPayload)', '  discard', 'runtime: debug object digest unchecked'),
  ('R06', 'runtime.nim', '  if payload.bytes.len == 0:', '  if false:', 'runtime: empty payload accepted'),
  ('R07', 'runtime.nim', '  if request.sourceGenerationMap.len == 0:', '  if false:', 'runtime: no source generations accepted'),
  ('R08', 'runtime.nim', '    if request.targetSymbols.len > 0:\n      request.targetSymbols[0]', '    if false:\n      request.targetSymbols[0]', 'runtime: resolves function name, not target symbol'),
  ('R09', 'runtime.nim', '      elif target.binding == HcrSymbolBindingLocal or target.image.len > 0 or\n          target.linkValue != 0:', '      elif target.binding == HcrSymbolBindingLocal:', 'runtime: image/linkValue-qualified ref resolved by bare name'),
  ('R10', 'runtime.nim', '  if targetEntryAddress == 0:', '  if false:', 'runtime: address 0 accepted'),
  ('R11', 'runtime.nim', '    oldCodeRetained: result.transactionEvidence.retainedRegionAddresses.len > 0,', '    oldCodeRetained: true,', 'runtime: oldCodeRetained always true'),
  ('R12', 'runtime.nim', '      "lineTableDigest": entry.lineTableDigest\n', '      "lineTableDigest": ""\n', 'runtime: generation-map digest ignores lineTableDigest'),
  ('R13', 'runtime.nim', '      runtime.targetEnv.retainOldPatchRegion.isNil:', '      false:', 'runtime: missing retainOldPatchRegion op accepted'),
  ('R14', 'runtime.nim', '  requirePayloadDigest("unwindMetadataPayload", request.unwindMetadataPayload)', '  discard', 'runtime: unwind metadata digest unchecked'),
  ('R15', 'runtime.nim', '  if runtime.resolveTargetSymbol.isNil:', '  if false:', 'runtime: missing resolver accepted'),
  ('J01', 'json_view.nim', '  of hmdCoordinatorToAgent: "coordinator-to-agent"', '  of hmdCoordinatorToAgent: "agent-to-coordinator"', 'json view: direction name'),
  ('J02', 'json_view.nim', '    "rawFrameByteCount": entry.rawFrame.len,', '    "rawFrameByteCount": 0,', 'json view: raw frame byte count'),
  ('J03', 'json_view.nim', '  if delivery.patchFailed.isSome:', '  if false:', 'json view: patchFailed dropped'),
  ('J04', 'json_view.nim', '  result["lifecycleEvents"] = %delivery.session.lifecycleEvents', '  discard', 'json view: lifecycle events dropped'),
  ('W01', 'windows_debugger.nim', '  let attached = debugger != hwdNone', '  let attached = debugger == hwdWinDbg', 'selection: only WinDbg counts as attached'),
  ('W02', 'windows_debugger.nim', '        accepted: false,', '        accepted: true,', 'selection: direct under debugger accepted'),
  ('W03', 'windows_debugger.nim', '        delivery: hwpdSharedLibrary,\n        detail: debugger.debuggerName &', '        delivery: hwpdDirect,\n        detail: debugger.debuggerName &', 'selection: automatic under debugger stays direct'),
  ('W04', 'windows_debugger.nim', '  of hwpmSharedLibrary:\n    HcrWindowsDebuggerSelection(\n      accepted: true,\n      delivery: hwpdSharedLibrary,', '  of hwpmSharedLibrary:\n    HcrWindowsDebuggerSelection(\n      accepted: true,\n      delivery: hwpdDirect,', 'selection: explicit shared-library mode delivers direct'),
]
```
