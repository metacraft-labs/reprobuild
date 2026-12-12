## The width of an engine started inside a `runquota jobserver` bridge.
##
## WHY. A bridge hands its whole width out as GNU make jobserver tokens and
## removes `RUNQUOTA_PARENT_LEASE` from its command's environment: the width
## is already out, so nothing below it may take a sub-lease of the bridge's
## lease. An engine in the bridge's tree therefore sees no parent. If it asked
## the host for its actions' leases it would wait behind its own ancestor for
## ever whenever the bridge holds the budget, and would count the same slots
## twice whenever it did not. A recursive make in the same place takes tokens
## from the jobserver it inherited; so does the engine.
##
## HOW.
##
## * The bridge is found the way `runquota run` finds it: `MAKEFLAGS`, else
##   `CARGO_MAKEFLAGS`, naming the FIFO the bridge exported as
##   `RUNQUOTA_JOBSERVER_FIFO` (RunQuota's `jobserver_env`). A parent lease in
##   the environment is nearer than any bridge (a bridge removes the
##   variable), so a caller consults this only when there is none.
## * The engine's process holds one implicit token, as every jobserver client
##   does; that is its minimum. It takes further tokens only while they are
##   free, up to its preferred width (its configured action concurrency) less
##   one, and starts with what it got within one resize poll of the bridge
##   (RunQuota's `TokenWaitMillis`). Short of its preferred width, it asks a
##   bridge that narrowed itself to grow (`askBridgeToGrow`) and collects for
##   `GrowAnswerMillis` more, as RunQuota's own nested clients do. It never
##   blocks for more: a client that holds tokens would otherwise starve a
##   nested one whose tokens come back only when its own ancestor ends. The
##   width it got is its action concurrency.
## * A marker whose path is gone names no bridge: `inheritedJobserver`
##   reports none, so the engine is not joined and takes leases as any build
##   does (variables a bridge left behind when it ended must not run a build
##   at once, without admission). A marker whose path exists but cannot be
##   used -- not a FIFO, or a FIFO this process may not open -- leaves width
##   1 on the implicit token, as GNU make runs `-j1` without its jobserver,
##   and says why once per process; the host is never asked, and nothing is
##   written to the path.
## * One process holds one set of tokens. A nested engine pass in the same
##   process (an inline node's) shares the width the outer pass took instead
##   of taking more on an implicit token it does not have; the tokens go back
##   when the last pass of the process leaves (`leaveInheritedBridge`).
##
## The token reads and writes are RunQuota's own (`bridge_join`), so the two
## clients cannot drift apart on the protocol.
##
## Process-wide state, deliberately: the tokens belong to the process, not to
## one engine pass, and the bookkeeping is plain integers and a string on the
## heap of the one thread that schedules.

when defined(posix):
  import runquota_cli_support/jobserver_env
  import runquota_cli_support/bridge_join
  export jobserver_env.InheritedJobserver, jobserver_env.inheritedJobserver

type
  BridgeWidth* = object
    joined*: bool ## a bridge was found and this pass runs inside it
    width*: int ## the action concurrency: the tokens taken plus one
    fifo*: string ## the bridge's FIFO, for diagnostics
    tokens*: int ## the tokens this process holds

when defined(posix):
  var heldTokens = BridgeTokens(fd: -1)
  var joinDepth = 0
  var unusableFifoNoted = false
    ## Whether this process has said its bridge's FIFO cannot be used.
  var joinedWidth = 0
  var joinedFifo = ""

  proc joinInheritedBridge*(jobserver: InheritedJobserver;
                            preferredWidth: int): BridgeWidth =
    ## Joins the bridge `jobserver` names (`inheritedJobserver()`), taking
    ## free tokens up to `preferredWidth - 1` within one resize poll. Every
    ## join is paired with one `leaveInheritedBridge`. A process that has
    ## already joined gets the width it took then.
    if jobserver.fifo.len == 0:
      return BridgeWidth(joined: false, width: max(1, preferredWidth))
    if joinDepth > 0:
      inc joinDepth
      return BridgeWidth(joined: true, width: joinedWidth, fifo: joinedFifo,
        tokens: heldTokens.held.len)
    let wanted = bridgeWidthWanted(preferredWidth, jobserver.jobs)
    var why = ""
    heldTokens = BridgeTokens(fd: openBridgeFifo(jobserver.fifo, why))
    if heldTokens.fd >= 0:
      # A termination signal cannot end this early: the engine's own
      # termination guard owns those, and the wait is one resize poll.
      # A bridge that narrowed itself over an idle gap keeps its tokens
      # withdrawn until someone asks: short of what it wanted, the engine
      # asks the bridge to grow and collects a little longer for the answer,
      # exactly as `runquota run` and `acquire` do (`runInsideBridge`).
      # Without the request every build after an idle gap ran at width 1.
      if heldTokens.takeTokens(wanted - 1) and
          heldTokens.held.len < wanted - 1 and
          askBridgeToGrow(jobserver.fifo):
        discard heldTokens.takeTokens(wanted - 1, GrowAnswerMillis)
    elif not unusableFifoNoted:
      # Width 1 on the implicit token. Said once per process: a later pass
      # of the same process meets the same FIFO.
      unusableFifoNoted = true
      stderr.writeLine("repro: the jobserver bridge's FIFO " &
        jobserver.fifo & " (" & JobserverFifoEnvVar & ") cannot be used (" &
        why & "); running at width 1 on this build's own token")
    joinDepth = 1
    joinedWidth = 1 + heldTokens.held.len
    joinedFifo = jobserver.fifo
    BridgeWidth(joined: true, width: joinedWidth, fifo: joinedFifo,
      tokens: heldTokens.held.len)

  proc leaveInheritedBridge*() =
    ## Pairs a `joinInheritedBridge`; the last one gives every token back.
    if joinDepth <= 0:
      return
    dec joinDepth
    if joinDepth == 0:
      heldTokens.giveTokensBack()
      joinedWidth = 0
      joinedFifo = ""
else:
  type InheritedJobserver* = object
    ## Windows bridges serve a semaphore, which the engine does not join yet.
    fifo*: string
    jobs*: int

  proc inheritedJobserver*(): InheritedJobserver = InheritedJobserver()

  proc joinInheritedBridge*(jobserver: InheritedJobserver;
                            preferredWidth: int): BridgeWidth =
    BridgeWidth(joined: false, width: max(1, preferredWidth))

  proc leaveInheritedBridge*() = discard
