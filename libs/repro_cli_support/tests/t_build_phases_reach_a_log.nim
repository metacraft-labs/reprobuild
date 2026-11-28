## A build whose stderr is a log -- CI, a pipe, `2>&1` into a file -- shows
## each phase of its preparation as a line when the phase starts, the phases
## a daemon worker forwards as well as its own, and a "still ..." line while
## one phase runs long with nothing else written.
##
## ## The defect this locks out
##
## codetracer CI, 2026-11-28, repro 0.2.36. A `ct-build` job wrote
## "preparing build" and then nothing for 88 minutes, until its bound killed
## it; only then did "loading project interface" appear, the redrawn phase
## text finally ending in a newline. The stall dump showed the build working:
## interface extraction of one cross-repo producer after another, a `nim c`
## of each producer's `repro.nim`. A `story-parity` job, whose build was
## daemon-hosted, printed nothing at all for 45 minutes: the worker rendered
## its phases to its own stderr, which goes nowhere, and only engine action
## events reached the client. Neither log could tell work from a hang.
##
## Before the fix:
##
## * `renderPhase` wrote `\rpreparing build` with no newline, so in a log a
##   phase was not a line until the next newline, however far away;
## * `tryRenderDaemonProgress` did not know a `phase` event, so a worker had
##   no way to hand one to the client;
## * nothing was written while one phase ran.
##
## ## What is graded, and how
##
## The renderer is driven in a child (this binary re-executed with a flag)
## whose stderr is a pipe, as it is in CI, so the renderer decides for itself
## that stderr is not a terminal. The child renders two phases of its own,
## one forwarded the way a worker forwards it, repeats a phase (written once),
## and then waits with the heartbeat at one second. The parent reads the
## child's stderr and checks each phase arrived as a whole line, in order,
## and that the wait produced "still" lines naming the current phase.
##
## A worker's side is graded too: a renderer with a `phaseSink` hands its
## phases to the sink, in the payload `tryRenderDaemonProgress` reads, and
## writes nothing itself.
##
## Mocking: none. The renderer's own stderr, a real pipe, the real heartbeat
## thread. The `phaseSink` closure in the second case is the one stand-in:
## it records what a daemon worker's `eventSink` would carry, and it is not a
## mock because it is exactly the closure `executeBuildTarget` installs,
## minus the socket write.

import std/[importutils, json, os, osproc, streams, strutils, unittest]

import repro_core/process_streams
import repro_cli_support {.all.}

privateAccess(BuildProgressRenderer)

const childFlag = "--repro-test-phases-child"

block:
  let params = commandLineParams()
  if params.len == 1 and params[0] == childFlag:
    var renderer = newBuildProgressRenderer(bpmBarLine, bpbsOverlay)
    renderer.renderPhase("preparing build")
    renderer.renderPhase("loading project interface")
    renderer.renderPhase("loading project interface")
    let forwarded = $(%*{"event": "phase",
      "phase": "loading cross-repo producer \"isonim-tui\""})
    if not renderer.tryRenderDaemonProgress(forwarded):
      stderr.writeLine("FORWARDED-PHASE-NOT-RENDERED")
    sleep(3_500)
    renderer.closeProgress()
    stderr.writeLine("PROGRESS-CLOSED")
    sleep(2_500)
    stderr.writeLine("CHILD-DONE")
    quit(0)

suite "build phases reach a log":
  test "phases are lines, forwarded phases included, and a long one says it is still running":
    putEnv("REPRO_PROGRESS_HEARTBEAT_SECONDS", "1")
    defer: delEnv("REPRO_PROGRESS_HEARTBEAT_SECONDS")
    # stderr only, through a pipe: the child's stderr is not a terminal.
    let child = startProcess(getAppFilename(), args = [childFlag],
      options = {})
    let output = drainStream(child.errorStream)
    let code = child.waitForExit()
    child.close()
    checkpoint("child stderr:\n" & output)
    check code == 0
    let lines = output.splitLines()
    let prep = lines.find("repro: preparing build")
    let iface = lines.find("repro: loading project interface")
    let producer =
      lines.find("repro: loading cross-repo producer \"isonim-tui\"")
    check prep >= 0
    check iface > prep
    check producer > iface
    check output.count("repro: loading project interface\n") == 1
    check "FORWARDED-PHASE-NOT-RENDERED" notin output
    var still = 0
    for line in lines:
      if line.startsWith("repro: still loading cross-repo producer \"isonim-tui\" ("):
        inc still
    check still >= 2
    # Nothing was redrawn in place: a carriage return is what a log loses.
    check '\r' notin output
    # The heartbeat stops with the build's progress output.
    let closed = lines.find("PROGRESS-CLOSED")
    let done = lines.find("CHILD-DONE")
    check closed > producer
    check done == closed + 1

  test "a worker's renderer hands its phases to the client and writes nothing":
    var forwarded: seq[string] = @[]
    var renderer = newBuildProgressRenderer(bpmBarLine, bpbsOverlay)
    renderer.phaseSink = proc (phase: string) =
      forwarded.add($(%*{"event": "phase", "phase": phase}))
    renderer.renderPhase("preparing build")
    renderer.renderPhase("running provider compile")
    check forwarded.len == 2
    check renderer.lastLen == 0
    check renderer.lastPhase == ""
    # The payload is the one the client renders.
    var client = newBuildProgressRenderer(bpmQuiet, bpbsOverlay)
    for payload in forwarded:
      check client.tryRenderDaemonProgress(payload)
