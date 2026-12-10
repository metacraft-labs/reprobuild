# Mutation register — `libs/repro_store_daemon` (dev store daemon protocol, client and runtime)

**What is under test.** The development store daemon library: the frame
codec and per-user paths (`protocol.nim`), the client that authenticates and
talks to the daemon and falls back to a direct realize (`client.nim`), and
the daemon itself — start-up, lock, dispatch, realize, release, shutdown and
the rendered status (`runtime.nim`). The behaviour measured is the one the
module's doc comments promise; no production code was changed.

**Why this file exists.** Same reason as the other registers here: a kill
rate is a claim about what a suite can detect, and every leg below can be
re-measured from this file alone — target, exact text replaced, exact
replacement, the binary to rebuild, and the case that goes red.

**How to re-measure one leg.** From the repository root, inside the dev
shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, the old text occurs once)
nim c --threads:on --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restoration is **by file copy against a hash recorded first**, never by
re-editing. The pass that produced the verdicts below did exactly that for
every leg, one mutant at a time, and stopped at the first red binary.

Binaries:

| short name | test source |
|---|---|
| `UNIT` | `tests/unit/t_store_daemon_frames_paths_and_requests.nim` (added with this register) |
| `DAEMON` | `tests/integration/t_store_daemon_dev_daemon_serves_its_protocol.nim` (added with this register) |
| `FRAME` | `tests/unit/t_store_daemon_tarball_archive_detail_frame.nim` |
| `NONREDIST` | `tests/unit/t_tarball_non_redistributable.nim` |
| `ENDPOINTS` | `tests/unit/t_default_daemon_endpoints_fit_the_socket_address_limit.nim` |
| `DECODER` | `tests/unit/t_binary_decoder_secondary_counts.nim` |
| `CMDLINES` | `tests/integration/t_cs_m6_role_process_command_lines.nim` |
| `REFUSES` | `tests/integration/t_store_daemon_client_refuses_a_daemon_of_another_user.nim` |

`DAEMON` needs no `repro` build: it hands `startDevDaemon` its own binary as
the daemon image, and that copy runs the production `runDevDaemonForeground`.
So a mutant of `runtime.nim` reaches the daemon process by rebuilding the
test alone.

## Result

81 mutants: 31 in `protocol.nim`, 19 in `client.nim`, 31 in `runtime.nim`.
They were applied one at a time with a hand-rolled harness (the repository has
no mutation tool for Nim). The harness used exact string replacement, rebuilt
each selected binary with a warm nimcache, ran it under `timeout 300`, and
stopped at the first red binary. It restored each file by copy and checked the
sha256 afterwards. All 81 restores matched.

| | killed | survived | of which equivalent | kill rate |
|---|---|---|---|---|
| **before** (the module's tests at `2075be954`) | 7 | 74 | 1 | **8.6 %** (7/81) |
| **after** (plus `UNIT` and `DAEMON`) | 75 | 6 | 1 | **92.6 %** (75/81); 93.8 % of the 80 non-equivalent |

Before, the kills were P12, P13 (`NONREDIST`), P24, P25, P26
(`ENDPOINTS`), C15 (`FRAME`) and R01 (`CMDLINES`). After, `UNIT` killed 31
and `DAEMON` killed 37 of the remaining 74, and six survived:

| mutant | disposition |
|---|---|
| P31 | equivalent: dead code |
| C02 | not killable here: needs a listener of another uid (`REFUSES` covers it with user namespaces) |
| R25 | not killable here: same reason as C02 |
| R09 | timing only (a chance red in the pass, counted as survived) |
| R12 | timing only |
| R32 | not reachable without a race |

Where it was measured: Linux x86-64, the Nim 2.3.1 fork of the Reprobuild
dev shell, running as root in a container. The "before" pass ran the tests
at `2075be954`. The "after" pass ran with `UNIT` and `DAEMON` as committed,
except that their non-POSIX skip cases had other names at the time (nothing
a Linux run executes differed). `UNIT` passes 25 of 25 and `DAEMON` 14 of
14 at the head. `DAEMON` also passed 30 consecutive runs, to rule out a
flaky case.

## Reach: which binaries each leg ran

A test that never calls the mutated code cannot kill it. So that the
"before" pass would fit in a working session (about 75 s for each surviving
protocol leg), each leg ran only the baseline binaries that reach its file:

* `protocol.nim`: `NONREDIST`, `ENDPOINTS`, `FRAME`, `DECODER`;
* `client.nim`: `FRAME` (the only baseline test here that calls the client);
* `runtime.nim`: `CMDLINES` for R01 only. `CMDLINES` calls nothing in
  `runtime.nim` except `storeServeArgs`, so R02–R32 were not run "before".
  They are listed as *not run* below and counted as survived.

`REFUSES` was never run per leg. Every one of its cases skips in this
container: root has no `/etc/subuid` range, so `unshare --user
--map-root-user --map-auto` fails, and the test says so. Where user
namespaces are available it also kills C02 and R25.

The "after" pass ran `UNIT` and `DAEMON` first, then the same baseline
binaries, on every leg the "before" pass had not killed.

## Defect found: a negative `int64` field cannot cross a frame

`protocol.readI64` is `int64(buf.readU64Le(pos))`. `writeI64` writes a
negative value as its two's-complement `uint64`, and converting that back
raises `RangeDefect`. That is a Defect, which no `except CatchableError` in
the client catches.

So a status whose `uptimeSeconds` (or `pid`) is negative kills the client
that reads it. `statusFor` computes the uptime from the wall clock
(`getTime().toUnix - startedAt.toUnix`), so a clock stepped backwards
while the daemon runs makes it negative. R09 exposed this: it makes the
uptime negative, and twice in six reruns `queryDevStatus` died in
`readI64` with `value out of range [RangeDefect]`.

No test for it is committed, because it would be red until the codec is
fixed. Fixing it is out of scope for a tests-only change.

## Legs

### P01 — readFrame: drop the frame-magic check

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
      if header[i] != byte(ord(FrameMagic[i])):
  ```
* **with**
  ```nim
      if false and header[i] != byte(ord(FrameMagic[i])):
  ```
* **before** survived
* **after** killed by `DAEMON` — red: malformed frames are answered with an error naming the problem

### P02 — readFrame: drop the frame protocol-version check

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if version != StoreDaemonProtocolVersion:
      raise newException(ValueError,
        "unsupported store-daemon protocol version: "
  ```
* **with**
  ```nim
    if false:
      raise newException(ValueError,
        "unsupported store-daemon protocol version: "
  ```
* **before** survived
* **after** killed by `DAEMON` — red: malformed frames are answered with an error naming the problem

### P03 — readBool: negate the decoded flag

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result = buf[pos] != 0
  ```
* **with**
  ```nim
    result = buf[pos] == 0
  ```
* **before** survived
* **after** killed by `UNIT` — red: a status body keeps every field in its own slot; red: a status body says not running when the daemon is not

### P04 — readBool: bound >= -> >

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if pos >= buf.len:
      raise newException(ValueError, "truncated boolean")
  ```
* **with**
  ```nim
    if pos > buf.len:
      raise newException(ValueError, "truncated boolean")
  ```
* **before** survived
* **after** killed by `UNIT` — red: a truncated status body is refused, not read past its end

### P05 — statusBody: swap prefix and root counts

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeU32Le(uint32(status.realizedPrefixCount))
    result.writeU32Le(uint32(status.rootCount))
  ```
* **with**
  ```nim
    result.writeU32Le(uint32(status.rootCount))
    result.writeU32Le(uint32(status.realizedPrefixCount))
  ```
* **before** survived
* **after** killed by `UNIT` — red: a status body keeps every field in its own slot

### P06 — parseStatusBody: swap pid and uptime

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.pid = body.readI64(pos)
    result.uptimeSeconds = body.readI64(pos)
  ```
* **with**
  ```nim
    result.uptimeSeconds = body.readI64(pos)
    result.pid = body.readI64(pos)
  ```
* **before** survived
* **after** killed by `UNIT` — red: a status body keeps every field in its own slot; red: a status body says not running when the daemon is not

### P07 — syntheticBody: swap holder and root ids

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeString(req.payload)
    result.writeString(req.holderId)
    result.writeString(req.rootId)
  ```
* **with**
  ```nim
    result.writeString(req.payload)
    result.writeString(req.rootId)
    result.writeString(req.holderId)
  ```
* **before** survived
* **after** killed by `UNIT` — red: a synthetic realize body keeps holder, root and delay apart

### P08 — syntheticBody: drop delayMs

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeU32Le(uint32(req.delayMs))
  ```
* **with**
  ```nim
    result.writeU32Le(0'u32)
  ```
* **before** survived
* **after** killed by `UNIT` — red: a synthetic realize body keeps holder, root and delay apart

### P09 — parseRealizeResponseBody: optional tail bound < -> <=

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if pos < body.len:
      result.installMethod
  ```
* **with**
  ```nim
    if pos <= body.len:
      result.installMethod
  ```
* **before** survived
* **after** killed by `UNIT` — red: a realize response without the trailing fields still parses

### P10 — parseRealizeResponseBody: never read the optional tail

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if pos < body.len:
      result.installMethod
  ```
* **with**
  ```nim
    if false:
      result.installMethod
  ```
* **before** survived
* **after** killed by `UNIT` — red: a realize response keeps every field in its own slot

### P11 — realizeResponseBody: swap rootId and writerMode

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeString(res.rootId)
    result.writeString(res.writerMode)
  ```
* **with**
  ```nim
    result.writeString(res.writerMode)
    result.writeString(res.rootId)
  ```
* **before** survived
* **after** killed by `UNIT` — red: a realize response keeps every field in its own slot; red: a realize response without the trailing fields still parses

### P12 — externalRealizeBody: stripComponents off by one

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
  uint32(max(req.stripComponents, 0))
  ```
* **with**
  ```nim
  uint32(max(req.stripComponents, 0) + 1)
  ```
* **before** killed by `NONREDIST` — red: the daemon frame carries it in both states
* **after** killed (already red before; not re-run)

### P13 — externalRealizeBody: drop nonRedistributable

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeU32Le(if req.nonRedistributable: 1'u32 else: 0'u32)
  ```
* **with**
  ```nim
    result.writeU32Le(0'u32)
  ```
* **before** killed by `NONREDIST` — red: the daemon frame carries it in both states
* **after** killed (already red before; not re-run)

### P14 — externalRealizeBody: swap expression file and requester dir

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeString(req.nixExpressionFile)
    result.writeString(req.nixRequesterDir)
  ```
* **with**
  ```nim
    result.writeString(req.nixRequesterDir)
    result.writeString(req.nixExpressionFile)
  ```
* **before** survived
* **after** killed by `UNIT` — red: an external realize body keeps every listed field in its own slot

### P15 — externalRealizeBody: drop tarball mirrors

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeStringSeq(req.tarballMirrors)
  ```
* **with**
  ```nim
    result.writeStringSeq(newSeq[string]())
  ```
* **before** survived
* **after** killed by `UNIT` — red: an external realize body keeps every listed field in its own slot

### P16 — externalRealizeBody: drop prune paths

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeString(req.executableAlias)
    result.writeStringSeq(req.prunePaths)
  ```
* **with**
  ```nim
    result.writeString(req.executableAlias)
    result.writeStringSeq(newSeq[string]())
  ```
* **before** survived
* **after** killed by `UNIT` — red: an external realize body keeps every listed field in its own slot

### P17 — helloBody: announce the wrong protocol version

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeU16Le(StoreDaemonProtocolVersion)
    result.writeString(clientName)
  ```
* **with**
  ```nim
    result.writeU16Le(StoreDaemonProtocolVersion + 1)
    result.writeString(clientName)
  ```
* **before** survived
* **after** killed by `UNIT` — red: Hello announces this build's protocol version and client name

### P18 — helloAckBody: drop capabilities

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeString(StoreDaemonCapabilities)
  ```
* **with**
  ```nim
    result.writeString("")
  ```
* **before** survived
* **after** killed by `UNIT` — red: HelloAck carries profile, store root, capabilities and pid

### P19 — parseHelloAck: swap profile and storeRoot

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.profile = body.readString(pos)
    result.storeRoot = body.readString(pos)
    result.capabilities
  ```
* **with**
  ```nim
    result.storeRoot = body.readString(pos)
    result.profile = body.readString(pos)
    result.capabilities
  ```
* **before** survived
* **after** killed by `UNIT` — red: HelloAck carries profile, store root, capabilities and pid

### P20 — releaseRootBody: swap holder and root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    result.writeString(holderId)
    result.writeString(rootId)
  
  proc parseReleaseRootBody
  ```
* **with**
  ```nim
    result.writeString(rootId)
    result.writeString(holderId)
  
  proc parseReleaseRootBody
  ```
* **before** survived
* **after** killed by `UNIT` — red: a release-root body keeps the holder and the root apart

### P21 — parseErrorBody: return empty message

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    var pos = 0
    body.readString(pos)
  ```
* **with**
  ```nim
    var pos = 0
    discard body.readString(pos)
    ""
  ```
* **before** survived
* **after** killed by `UNIT` — red: an error body carries its message

### P22 — endpointIsInPrivateDevRuntimeDir: == -> !=

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
        os.normalizedPath(parentDir(endpoint)) ==
  ```
* **with**
  ```nim
        os.normalizedPath(parentDir(endpoint)) !=
  ```
* **before** survived
* **after** killed by `UNIT` — red: only an endpoint in the private directory is treated as in it; red: admitting a default endpoint creates its private directory 0700; red: a private directory that is not private refuses the endpoint, never 'not running'

### P23 — admitDevEndpointDir: never admit the private directory

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if endpointIsInPrivateDevRuntimeDir(endpoint):
      admitDevRuntimeDir()
  ```
* **with**
  ```nim
    if false:
      admitDevRuntimeDir()
  ```
* **before** survived
* **after** killed by `UNIT` — red: admitting a default endpoint creates its private directory 0700; red: a private directory that is not private refuses the endpoint, never 'not running'

### P24 — devRuntimeDir: ignore XDG_RUNTIME_DIR

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
      if xdgRuntimeDirSet(): getEnv("XDG_RUNTIME_DIR")
  ```
* **with**
  ```nim
      if false: getEnv("XDG_RUNTIME_DIR")
  ```
* **before** killed by `ENDPOINTS` — red: the store daemon's endpoint under XDG_RUNTIME_DIR is used as given
* **after** killed (already red before; not re-run)

### P25 — privateDevRuntimeDir: never fall back to /tmp

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
      if not ipcEndpointFits(result / devEndpointLeaf()):
  ```
* **with**
  ```nim
      if false:
  ```
* **before** killed by `ENDPOINTS` — red: the store daemon's default endpoint fits under a long TMPDIR
* **after** killed (already red before; not re-run)

### P26 — defaultDevEndpoint: ignore REPROSTORED_ENDPOINT

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if override.len > 0:
      return override
  ```
* **with**
  ```nim
    if false:
      return override
  ```
* **before** killed by `ENDPOINTS` — red: an explicit endpoint override is respected verbatim
* **after** killed (already red before; not re-run)

### P27 — statusFileForEndpoint: wrong suffix

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    devRuntimeDir() / (leaf & ".status")
  ```
* **with**
  ```nim
    devRuntimeDir() / (leaf & ".stat")
  ```
* **before** survived
* **after** killed by `UNIT` — red: the status file is the endpoint's name with .status, in the runtime directory

### P28 — defaultDevStoreRoot: ignore XDG_CACHE_HOME

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
      let base = if xdg.len > 0: xdg else: getEnv("HOME") / ".cache"
  ```
* **with**
  ```nim
      let base = getEnv("HOME") / ".cache"
  ```
* **before** survived
* **after** killed by `UNIT` — red: the default store root follows XDG_CACHE_HOME, else ~/.cache

### P29 — devStoreRoot: ignore the explicit root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if explicit.len > 0:
      explicit
  ```
* **with**
  ```nim
    if false:
      explicit
  ```
* **before** survived
* **after** killed by `UNIT` — red: an explicit store root wins over the default

### P30 — parsePrefixIdHex: accept short ids

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
    if hex.len != 64:
  ```
* **with**
  ```nim
    if hex.len > 64:
  ```
* **before** survived
* **after** killed by `UNIT` — red: a realization id is exactly 64 hex characters

### P31 — prefixIdHex: uppercase hex

* **target** `libs/repro_store_daemon/src/repro_store_daemon/protocol.nim`
* **replace**
  ```nim
      result.add(toHex(int(b), 2).toLowerAscii())
  ```
* **with**
  ```nim
      result.add(toHex(int(b), 2))
  ```
* **before** survived
* **after** survived
* **disposition** **equivalent** — `protocol.prefixIdHex` is private (no `*`) and has no caller: `runtime.nim`'s `prefixIdHex(receipt.realizationHash)` resolves to `repro_local_store`'s exported `prefixIdHex`. The mutated proc is dead code, so no input can observe it. `DAEMON`'s tarball case does assert the reported hash is the receipt's in lowercase hex, which is the behaviour the dead copy would have provided.

### C01 — scopedRootId: swap holder and root segments

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    "dev/" & $currentUid() & "/" & safePathSegment(holderId, "holder") & "/" &
      safePathSegment(rootId, "root")
  ```
* **with**
  ```nim
    "dev/" & $currentUid() & "/" & safePathSegment(rootId, "root") & "/" &
      safePathSegment(holderId, "holder")
  ```
* **before** survived
* **after** killed by `UNIT` — red: a root is scoped by user, then holder, then root

### C02 — connectDevDaemon: drop the peer-identity check

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
      requireIpcListener(result, endpoint, "dev store daemon",
        ipcOwnIdentity(), "this user")
  ```
* **with**
  ```nim
      discard
  ```
* **before** survived
* **after** survived
* **disposition** **not killable in this container** — the mutant only differs when the listener at the endpoint is another account. `REFUSES` kills it where a user namespace with subordinate ids is available (`unshare --user --map-root-user --map-auto`); here root has no `/etc/subuid` range and every `REFUSES` case skips. Not marked equivalent: it is the peer-authentication check.

### C03 — connectDevDaemon: drop the daemon's hello error message

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if ack.kind == sdkError:
      raise newException(StoreDaemonClientError, parseErrorBody(ack.body))
    if ack.kind != sdkHelloAck:
  ```
* **with**
  ```nim
    if ack.kind != sdkHelloAck:
  ```
* **before** survived
* **after** killed by `DAEMON` — red: a daemon that answers Hello wrongly is refused

### C04 — connectDevDaemon: accept any reply to Hello

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if ack.kind != sdkHelloAck:
  ```
* **with**
  ```nim
    if false:
  ```
* **before** survived
* **after** killed by `DAEMON` — red: a daemon that answers Hello wrongly is refused

### C05 — connectDevDaemon: drop the profile check

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if parsed.version != StoreDaemonProtocolVersion or
        parsed.profile != StoreDaemonProfileDev:
  ```
* **with**
  ```nim
    if parsed.version != StoreDaemonProtocolVersion:
  ```
* **before** survived
* **after** killed by `DAEMON` — red: a daemon that answers Hello wrongly is refused

### C06 — connectDevDaemon: drop the HelloAck version check

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if parsed.version != StoreDaemonProtocolVersion or
  ```
* **with**
  ```nim
    if false or
  ```
* **before** survived
* **after** killed by `DAEMON` — red: a daemon that answers Hello wrongly is refused

### C07 — queryDevStatus: report a refused endpoint as not running

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    except StoreDaemonEndpointRefused:
      raise
    except CatchableError:
      result.running = false
  ```
* **with**
  ```nim
    except CatchableError:
      result.running = false
  ```
* **before** survived
* **after** killed by `UNIT` — red: a private directory that is not private refuses the endpoint, never 'not running'

### C08 — queryDevStatus: not-running status loses the endpoint

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    result.endpoint = endpoint
    var conn: IpcConn
  ```
* **with**
  ```nim
    var conn: IpcConn
  ```
* **before** survived
* **after** killed by `UNIT` — red: a daemon that is not running is reported as not-running with its endpoint

### C09 — directSyntheticRealize: invert already-realized status

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
        if outcome.outcome == roAlreadyPresent: "already-realized"
  ```
* **with**
  ```nim
        if outcome.outcome != roAlreadyPresent: "already-realized"
  ```
* **before** survived
* **after** killed by `DAEMON` — red: with no daemon the synthetic realize falls back to a direct, rooted one

### C10 — directSyntheticRealize: wrong writer mode

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
      writerMode: "direct",
  ```
* **with**
  ```nim
      writerMode: "daemon",
  ```
* **before** survived
* **after** killed by `DAEMON` — red: with no daemon the synthetic realize falls back to a direct, rooted one

### C11 — directSyntheticRealize: do not root the prefix

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    store.registerRoot(scoped, rkSession, currentUid())
    store.attachPrefixToRoot(scoped, prefixId)
    StoreDaemonRealizeResult(
  ```
* **with**
  ```nim
    StoreDaemonRealizeResult(
  ```
* **before** survived
* **after** killed by `DAEMON` — red: with no daemon the synthetic realize falls back to a direct, rooted one

### C12 — realizeSyntheticViaDaemon: lose the daemon's error message

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if frame.kind == sdkError:
      raise newException(StoreDaemonClientError, parseErrorBody(frame.body))
    raise newException(StoreDaemonClientError,
      "unexpected realize frame: "
  ```
* **with**
  ```nim
    raise newException(StoreDaemonClientError,
      "unexpected realize frame: "
  ```
* **before** survived
* **after** killed by `DAEMON` — red: a request for another store root is refused by name

### C13 — requestFromNixUse: drop the requester directory

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
      nixRequesterDir: getCurrentDir(),
  ```
* **with**
  ```nim
      nixRequesterDir: "",
  ```
* **before** survived
* **after** killed by `UNIT` — red: a nix request carries the client's working directory

### C14 — requestFromTarballUse: accept post-extract packages

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if hasPostExtractStep(plan.postExtract):
  ```
* **with**
  ```nim
    if false:
  ```
* **before** survived
* **after** killed by `UNIT` — red: a tarball package with a post-extraction step is not sent to the daemon

### C15 — requestFromTarballUse: keep the manifest path with inline entries

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
        if plan.record.closureEntries.len > 0: ""
  ```
* **with**
  ```nim
        if false: ""
  ```
* **before** killed by `FRAME` — red: inlined closure entries cross the frame and drop the file path
* **after** killed (already red before; not re-run)

### C16 — realizeExternalViaDaemon: send nix as tarball

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    socket.writeFrame(kind, externalRealizeBody(req))
  ```
* **with**
  ```nim
    socket.writeFrame(sdkTarballRealize, externalRealizeBody(req))
  ```
* **before** survived
* **after** killed by `DAEMON` — red: a nix realize is sent as nix and a tarball realize as tarball

### C17 — realizeSyntheticWithFallback: no fallback

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    except CatchableError:
      result = directSyntheticRealize(req)
  ```
* **with**
  ```nim
    except CatchableError:
      raise
  ```
* **before** survived
* **after** killed by `DAEMON` — red: with no daemon the synthetic realize falls back to a direct, rooted one

### C18 — releaseDevRoot: treat the ack as unexpected

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if frame.kind == sdkReleaseRootAck:
      return
  ```
* **with**
  ```nim
    if frame.kind == sdkReleaseRootAck:
      discard
  ```
* **before** survived
* **after** killed by `DAEMON` — red: realize, realize again, then release one root

### C19 — requestDevShutdown: treat the ack as unexpected

* **target** `libs/repro_store_daemon/src/repro_store_daemon/client.nim`
* **replace**
  ```nim
    if frame.kind == sdkShutdownAck:
      return
  ```
* **with**
  ```nim
    if frame.kind == sdkShutdownAck:
      discard
  ```
* **before** survived
* **after** killed by `DAEMON` — red: shutdown stops the daemon and removes its endpoint, status file and lock; red: a running daemon is used, and shut down, through the client

### R01 — storeServeArgs: swap values

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      StoreServeFlags.storeRoot, config.storeRoot,
      StoreServeFlags.endpoint, config.endpoint]
  ```
* **with**
  ```nim
      StoreServeFlags.storeRoot, config.endpoint,
      StoreServeFlags.endpoint, config.storeRoot]
  ```
* **before** killed by `CMDLINES` — red: the spawners below the program write words that parse back
* **after** killed (already red before; not re-run)

### R02 — acquireDevDaemonLock: lose the 'held by a live daemon' diagnosis

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
        if lockErr == EWOULDBLOCK or lockErr == EAGAIN:
          var detail = ""
  ```
* **with**
  ```nim
        if false:
          var detail = ""
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a second daemon on the same store root is refused while the first holds it

### R03 — acquireDevDaemonLock: never take the lock

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      let rc = cFlock(fd, LockExclusive or LockNonBlocking)
  ```
* **with**
  ```nim
      let rc = 0
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a second daemon on the same store root is refused while the first holds it

### R04 — releaseDevDaemonLock: leave the lockfile behind

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
        if fileExists(lock.lockPath) and
            readFile(lock.lockPath).contains("token=" & lock.token & "\n"):
          removeFile(lock.lockPath)
      except CatchableError:
        discard
      if lock.fd >= 0:
  ```
* **with**
  ```nim
        if false:
          removeFile(lock.lockPath)
      except CatchableError:
        discard
      if lock.fd >= 0:
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: shutdown stops the daemon and removes its endpoint, status file and lock

### R06 — runDevDaemonForeground: no status file

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    writeStatusFile(config)
  
    let startedAt
  ```
* **with**
  ```nim
  
    let startedAt
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a started daemon reports itself, its status file and its lock; red: shutdown stops the daemon and removes its endpoint, status file and lock

### R07 — runDevDaemonForeground: leave endpoint files on exit

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      closeIpcListener(listener)
      removeEndpointFiles(config)
  ```
* **with**
  ```nim
      closeIpcListener(listener)
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: shutdown stops the daemon and removes its endpoint, status file and lock

### R08 — statusFor: rootCount counts prefixes

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      rootCount: store.listRoots().len,
  ```
* **with**
  ```nim
      rootCount: store.listPrefixes().len,
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: realize, realize again, then release one root

### R09 — statusFor: negative uptime

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      uptimeSeconds: getTime().toUnix - startedAt.toUnix,
  ```
* **with**
  ```nim
      uptimeSeconds: startedAt.toUnix - getTime().toUnix,
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** timing-only
* **disposition** **timing only** — the uptime is whole seconds since start, and at the moment a test can first ask, it is `0` both ways. The pass recorded this leg red, and six reruns went red twice, each time in a different `DAEMON` case and only when a whole-second boundary passed between start and query. That is a chance kill, not a test of the behaviour, so it is counted as SURVIVED. What went red is itself a defect, described under *Defect found* below.

### R10 — realizeSyntheticDaemon: accept another store root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    if req.storeRoot.len > 0 and
        os.normalizedPath(req.storeRoot) != os.normalizedPath(config.storeRoot):
      raise newException(StoreDaemonRuntimeError,
        "request store root does not match daemon store root")
  
    var store
  ```
* **with**
  ```nim
    var store
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a request for another store root is refused by name

### R11 — realizeSyntheticDaemon: invert already-realized status

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
        if outcome.outcome == roAlreadyPresent: "already-realized"
  ```
* **with**
  ```nim
        if outcome.outcome != roAlreadyPresent: "already-realized"
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: realize, realize again, then release one root

### R12 — realizeSyntheticDaemon: ignore delayMs

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
        if req.delayMs > 0:
          sleep(req.delayMs)
  ```
* **with** *(nothing: the text is deleted)*
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** survived
* **disposition** **timing only** — `delayMs` only stretches the realize; its observable effect is duration (the `pending` count while a slow realize is in flight). Left unkilled on purpose (no timing tests). The frame itself carries `delayMs` (P08, killed by `UNIT`).

### R13 — ensureRequestStoreMatches: accept another store root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    if storeRoot.len > 0 and
        os.normalizedPath(storeRoot) != os.normalizedPath(config.storeRoot):
  ```
* **with**
  ```nim
    if false:
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a request for another store root is refused by name

### R14 — useDefForTarball: accept a relative closure manifest

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    if req.closureManifest.len > 0 and not req.closureManifest.isAbsolute:
  ```
* **with**
  ```nim
    if false:
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a tarball request with a relative closure manifest is refused by name

### R15 — handleClient: accept a first frame that is not Hello

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    if hello.kind != sdkHello:
  ```
* **with**
  ```nim
    if false:
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: malformed frames are answered with an error naming the problem

### R16 — handleClient: accept a Hello of another version

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    if parsed.version != StoreDaemonProtocolVersion:
      socket.writeFrame(sdkError,
  ```
* **with**
  ```nim
    if false:
      socket.writeFrame(sdkError,
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: malformed frames are answered with an error naming the problem

### R17 — handleClient: HelloAck without the store root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      helloAckBody(StoreDaemonProfileDev, config.storeRoot,
  ```
* **with**
  ```nim
      helloAckBody(StoreDaemonProfileDev, "",
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: malformed frames are answered with an error naming the problem

### R18 — handleClient: pending count leaks after a synthetic realize

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
        let res = realizeSyntheticDaemon(config, parseSyntheticBody(frame.body))
        socket.writeFrame(sdkRealizeResponse, realizeResponseBody(res))
      finally:
        dec pending
  ```
* **with**
  ```nim
        let res = realizeSyntheticDaemon(config, parseSyntheticBody(frame.body))
        socket.writeFrame(sdkRealizeResponse, realizeResponseBody(res))
      finally:
        discard
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: realize, realize again, then release one root

### R19 — handleClient: release-root acks without releasing

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      releaseRootDaemon(config, req.holderId, req.rootId)
  ```
* **with** *(nothing: the text is deleted)*
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: realize, realize again, then release one root

### R20 — releaseRootDaemon: swap holder and root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    store.deleteRoot(scopedRootId(holderId, rootId))
  ```
* **with**
  ```nim
    store.deleteRoot(scopedRootId(rootId, holderId))
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: realize, realize again, then release one root

### R21 — handleClient: shutdown acks but keeps serving

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      shuttingDown = true
  ```
* **with** *(nothing: the text is deleted)*
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: shutdown stops the daemon and removes its endpoint, status file and lock; red: a running daemon is used, and shut down, through the client

### R22 — handleClient: unsupported message error loses its text

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
        errorBody("unsupported store-daemon message: " & $frame.kind))
  ```
* **with**
  ```nim
        errorBody(""))
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: malformed frames are answered with an error naming the problem

### R23 — runDevDaemonForeground: endpoint held by another root exits 0

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
          return 0
        stderr.writeLine("reprostored --dev: endpoint already hosts store " &
          existing.storeRoot)
        return 2
  ```
* **with**
  ```nim
          return 0
        stderr.writeLine("reprostored --dev: endpoint already hosts store " &
          existing.storeRoot)
        return 0
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a daemon for another store root leaves a served endpoint alone

### R24 — runDevDaemonForeground: take over an endpoint another daemon serves

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      let existing = queryDevStatus(config.endpoint)
      if existing.running:
        if os.normalizedPath(existing.storeRoot) ==
            os.normalizedPath(config.storeRoot):
          stderr
  ```
* **with**
  ```nim
      let existing = queryDevStatus(config.endpoint)
      if false:
        if os.normalizedPath(existing.storeRoot) ==
            os.normalizedPath(config.storeRoot):
          stderr
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a daemon for another store root leaves a served endpoint alone

### R25 — runDevDaemonForeground: take over a refused endpoint

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    except StoreDaemonEndpointRefused:
      # Another account listens at this endpoint. Never unlink or replace its
      # socket (removeEndpointFiles / the bind's rename would): refuse.
      raise
  ```
* **with** *(nothing: the text is deleted)*
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** survived
* **disposition** **not killable in this container** — same reason as C02: `runDevDaemonForeground` only sees `StoreDaemonEndpointRefused` from `queryDevStatus` when another account listens at the endpoint (a private directory that is not private is refused earlier, by `admitDevEndpointDir`). `REFUSES` (`an endpoint another account holds is reported as held, never as not running`) covers it where user namespaces are available.

### R26 — renderStatus: render not-running as running

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    if not status.running:
      return "repro store daemon: not-running
  ```
* **with**
  ```nim
    if false:
      return "repro store daemon: not-running
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `UNIT` — red: a daemon that is not running is reported as not-running with its endpoint

### R27 — renderStatus: root-count shows the prefix count

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      "root-count: " & $status.rootCount & "\n" &
  ```
* **with**
  ```nim
      "root-count: " & $status.realizedPrefixCount & "\n" &
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `UNIT` — red: a running daemon's status names every field

### R28 — renderRefusedStatus: drop the reason

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      "endpoint: " & endpoint & "\n" &
      "reason: " & reason
  ```
* **with**
  ```nim
      "endpoint: " & endpoint
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `UNIT` — red: a refused endpoint is reported as refused, with the reason

### R29 — anchoredDevDaemonConfig: pass a relative store root through

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    if result.storeRoot.len > 0 and not isAbsolute(result.storeRoot):
  ```
* **with**
  ```nim
    if false:
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a relative store root and endpoint are anchored to the caller's directory

### R30 — anchoredDevDaemonConfig: pass a relative endpoint through

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
      if result.endpoint.len > 0 and not isAbsolute(result.endpoint):
  ```
* **with**
  ```nim
      if false:
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a relative store root and endpoint are anchored to the caller's directory

### R31 — startDevDaemon: do not refuse a daemon on another root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
    let existing = queryDevStatus(config.endpoint)
    if existing.running:
      if os.normalizedPath(existing.storeRoot) ==
          os.normalizedPath(config.storeRoot):
        return existing
      raise
  ```
* **with**
  ```nim
    let existing = queryDevStatus(config.endpoint)
    if existing.running:
      if os.normalizedPath(existing.storeRoot) ==
          os.normalizedPath(config.storeRoot):
        return existing
      if false: raise
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** killed by `DAEMON` — red: a daemon for another store root leaves a served endpoint alone

### R32 — waitForDevStatus: accept a daemon on another root

* **target** `libs/repro_store_daemon/src/repro_store_daemon/runtime.nim`
* **replace**
  ```nim
        raise newException(StoreDaemonRuntimeError,
          "running dev store daemon has incompatible root "
  ```
* **with**
  ```nim
        return status
        raise newException(StoreDaemonRuntimeError,
          "running dev store daemon has incompatible root "
  ```
* **before** not run: no baseline test that runs here reaches this code (see §Reach)
* **after** survived
* **disposition** **not reachable without a race** — `waitForDevStatus` sees another store root only if a different daemon takes the endpoint between `startDevDaemon`'s own check (which refuses it first: R31, killed) and the spawned daemon's bind. Observing it needs an interleaving a test cannot force without timing.

