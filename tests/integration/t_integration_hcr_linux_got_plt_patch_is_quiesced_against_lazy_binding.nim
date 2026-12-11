## Gate: on Linux x86_64 the ELF `.got.plt` rewriter writes the slot while
## the other threads are parked, and a lazy binding racing the patch never
## undoes it.
##
## `patchElfGotPlt` and `patchElfGotPltTx` (`repro_hcr_patch_elf_got_plt_tx`
## in `libs/repro_hcr_agent/c/repro_hcr_dispatch_table.c`) rewrite one
## `.got.plt` slot of a loaded image. Every dispatch-table write has to happen
## inside the window in which the provider's quiescence handshake holds every
## other thread of the process parked, and the new target has to survive a
## first call through the same slot that is racing the patch: a lazy binding
## that read the unbound slot before the patch stores the originally resolved
## address into it when it finishes, and if it finishes after the patch, the
## patch is gone.
##
## What each case provokes (the target is
## `test_hcr_linux_got_plt_patch_is_quiesced_against_lazy_binding_driver.c`):
##
## - handshake: one patch of an unbound lazy slot while 4 worker threads spin.
##   The quiescence handshakes counted around the call (`begin_count`) must
##   rise, and the handshake must have parked and resumed every worker.
## - race, in the two compositions production compiles the rewriter in (inside
##   the agent's translation unit, and on its own as `dispatch_table.nim`
##   `{.compile:}`s it): 8 workers make their first call through an unbound
##   lazy slot while this thread patches that slot, 1000 trials, each on a
##   freshly loaded image. A trial whose slot ends up holding the originally
##   resolved address lost the patch.
## - slow binding, in both compositions: the same race, 250 trials, with the
##   slot bound by a 64 KiB symbol name. The loader hashes and compares the
##   name in full, so each first call spends tens of microseconds inside the
##   loader's lazy binding, and the handshake regularly parks a worker
##   part-way through it. Parking alone does not save the patch then: the
##   parked binding stores the resolved address as soon as it is released.
##   This arm is what holds the rewriter to checking, while the threads are
##   parked, that none of them is part-way through a binding of the image.
##
## allowed_mocks: none. The libraries, the dynamic loader's lazy binding and
## the rewriter are all real; the rewriter is the production C file, compiled
## the two ways production compiles it. The one accommodation, explained in the
## driver's header, concerns a separate defect: the rewriter makes the slot's
## page read-only after the store even when it was writable, which turns a
## late lazy-binding store into SIGSEGV instead of the overwrite this gate is
## about. The target lets such a store through and counts it, and the gate
## asserts the count is 0.
##
## Conditions. The verdict (no trial lost its patch, no lazy-binding store hit
## the patched slot's page afterwards, a refused patch wrote nothing) is
## asserted over every trial. Whether a run provoked the race at all is read
## per trial: a worker's first call went through the unpatched slot while the
## patch call was still running ("racing"). A run in which no trial raced
## says nothing either way and is reported as an explained skip. The patch is
## made after a delay swept from 0 to 10 us across trials, because which of
## the patch's store and a released worker's first call comes first is
## decided within a few microseconds. Measured on a 4-vCPU x86_64 VM with the
## rewriter writing unquiesced, most race-arm trials raced and a sizeable
## minority of them lost the patch; the slow-binding arm lost most of its
## trials. With the handshake and no in-flight check, the race arms lost
## none and the slow-binding arm still lost the patch in many of its trials.

import std/unittest
import repro_test_support/reasoned_skip

when defined(linux) and defined(amd64):
  from repro_core/process_streams import drainStdoutAndStderr, drainStream
  import std/[json, os, osproc, strtabs, strutils]
  from repro_test_support import testCaseScratchSlug

  const
    RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
    AgentCDir = RepoRoot / "libs" / "repro_hcr_agent" / "c"
    DriverSource = RepoRoot / "tests" / "integration" /
      "test_hcr_linux_got_plt_patch_is_quiesced_against_lazy_binding_driver.c"
    HandshakeWorkers = 4
    RaceWorkers = 8
    RaceTrials = 1000
    SlowTrials = 250
    # The slow arm's symbol name: long enough that the loader's lazy binding of
    # the slot, which hashes the name and compares it in full, runs for tens of
    # microseconds inside the loader, so the handshake regularly parks a
    # thread part-way through it.
    SlowSymbolLength = 65536
    # A hang in the handshake must end the case, not the suite.
    TargetTimeoutSeconds = "600"

  type
    Built = object
      dir: string
      caller: string
      target: string

    TargetRun = object
      exitCode: int
      stdoutText: string
      stderrText: string
      payload: JsonNode

  proc gcc(args: openArray[string]; cwd: string) =
    let process = startProcess("gcc", workingDir = cwd, args = @args,
                               options = {poUsePath, poStdErrToStdOut})
    let output = drainStream(process.outputStream)
    let code = process.waitForExit()
    process.close()
    if code != 0:
      var shown: seq[string]
      for arg in args:
        # The slow arm's symbol define is 64 KiB; the message needs its head.
        shown.add(if arg.len > 120: arg[0 ..< 120] & "..." else: arg)
      raise newException(IOError, "gcc " & shown.join(" ") & " failed (exit " &
        $code & ")\n" & output)

  proc slowSymbolName(): string =
    "gotq_slow_" & repeat('x', SlowSymbolLength)

  proc buildTarget(agentComposition: bool; symbolName = ""): Built =
    ## The two libraries and one composition of the target, in a directory
    ## private to this case. `symbolName` replaces the slot's symbol (the
    ## slow-binding arm); empty keeps `gotq_callee`.
    result.dir = RepoRoot / "build" / "hcr-linux-got-plt-quiescence" /
      testCaseScratchSlug() / (if symbolName.len > 0: "slow" else: "plain")
    createDir(result.dir)
    let callee = result.dir / "libgotq_callee.so"
    let symbol =
      if symbolName.len > 0: @["-DGOTQ_SYMBOL_NAME=\"" & symbolName & "\""]
      else: @[]
    result.caller = result.dir / "libgotq_caller.so"
    gcc(@["-O2", "-g", "-fPIC", "-shared", "-DGOTQ_ROLE=1"] & symbol &
        @["-o", callee, DriverSource], result.dir)
    # `-z lazy` is the point of the image: without it the loader binds the
    # slot at load time and nothing can race the patch. It is named last so
    # it wins over a toolchain that adds `-z now` by default.
    gcc(@["-O2", "-g", "-fPIC", "-shared", "-nostartfiles", "-DGOTQ_ROLE=2"] &
        symbol & @["-o", result.caller, DriverSource, "-L" & result.dir,
        "-lgotq_callee", "-Wl,-rpath," & result.dir, "-Wl,-z,relro",
        "-Wl,-z,lazy"], result.dir)
    if agentComposition:
      result.target = result.dir / "gotq_target_agent"
      gcc(@["-O2", "-g", "-pthread", "-DGOTQ_AGENT_COMPOSITION"] & symbol &
          @["-I", AgentCDir, "-o", result.target, DriverSource, "-ldl"],
          result.dir)
    else:
      result.target = result.dir / "gotq_target_standalone"
      gcc(@["-O2", "-g", "-pthread"] & symbol & @["-I", AgentCDir, "-o",
          result.target, DriverSource,
          AgentCDir / "repro_hcr_dispatch_table.c", "-ldl"], result.dir)

  proc runTarget(built: Built; args: openArray[string]): TargetRun =
    # The slot must be bound lazily, so the environment must not ask the
    # loader to bind everything at load time.
    let env = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      if key != "LD_BIND_NOW":
        env[key] = value
    let process = startProcess("timeout",
      workingDir = built.dir,
      args = @["--signal=KILL", TargetTimeoutSeconds, built.target] & @args,
      env = env, options = {poUsePath})
    (result.stdoutText, result.stderrText) = drainStdoutAndStderr(process)
    result.exitCode = process.waitForExit()
    process.close()
    let trimmed = result.stdoutText.strip()
    if result.exitCode == 0 and trimmed.startsWith("{"):
      result.payload = parseJson(trimmed)
    else:
      raise newException(IOError, "target " & built.target & " " &
        args.join(" ") & " exited " & $result.exitCode &
        " with no result\nstdout: " & result.stdoutText & "\nstderr: " &
        result.stderrText)

  proc num(payload: JsonNode; key: string): int =
    payload[key].getInt()

  template verdictChecks(body: untyped) =
    ## `ck` is `check` that also remembers a failure, because `skip` overwrites
    ## the case's status and so must never follow a failed check: that would
    ## turn a regression into "conditions not met".
    var anyFailed {.inject.} = false
    template ck(condition: untyped) {.inject.} =
      if not (condition):
        anyFailed = true
      check condition
    body

  proc raceResult(agentComposition: bool; trials: int;
                  symbolName = ""): JsonNode =
    let built = buildTarget(agentComposition, symbolName)
    result = runTarget(built, ["race", built.caller, $RaceWorkers,
                               $trials]).payload
    # The measurement, in the log whatever the verdict.
    echo "    race result: " & $result

  template raceVerdict(p: JsonNode; trials: int) =
    verdictChecks:
      # The verdict, over every trial.
      ck p.num("lost") == 0
      ck p.num("faults_on_slot_page") == 0
      ck p.num("faults_from_loader") == 0
      ck p.num("refused_but_written") == 0
      ck p.num("applied") + p.num("refused") == trials
      # A refusal is a defined outcome that writes nothing, but a rewriter
      # that refused every trial in which a first call was racing it would
      # never patch a busy process.
      if p.num("racing") > 0:
        ck p.num("racing_applied") > 0
      elif not anyFailed:
        let reason = "conditions not met: no trial raced (no worker's " &
          "first call went through the unpatched slot while the patch call " &
          "ran) on " & $p.num("online_cpus") & " online CPUs; result " & $p
        # The line the HCR lane keys on to report NO VERDICT rather than a
        # refusal (`scripts/lib/hcr_lane_verdict.sh`).
        echo "HCR-CONDITIONS-NOT-MET: " &
          "integration_hcr_linux_got_plt_patch_is_quiesced_against_lazy_binding: " &
          reason
        skip(reason)

  suite "integration_hcr_linux_got_plt_patch_is_quiesced_against_lazy_binding":
    test "a got.plt patch in a multithreaded target runs inside a quiescence handshake":
      let built = buildTarget(agentComposition = true)
      let run = runTarget(built, ["handshake", built.caller,
                                  $HandshakeWorkers])
      let p = run.payload
      echo "    handshake result: " & $p
      require p.num("unbound_before") == 1
      require p.num("lazy_setup") == 1
      check p.num("rc") == 0
      check p.num("post_call") == 7 + 1000
      check p.num("begin_count_after") > p.num("begin_count_before")
      check p.num("last_status") == 0
      check p.num("held_after") == 0
      check p.num("signalled") == HandshakeWorkers
      check p.num("parked") == HandshakeWorkers
      check p.num("resumed") == HandshakeWorkers
      check p.num("faults_on_slot_page") == 0

    test "a first call racing the patch never overwrites it (agent translation unit)":
      let p = raceResult(agentComposition = true, RaceTrials)
      # Setup, read before each trial starts: every trial began with an
      # unbound slot in an image the loader had set up for lazy binding, and
      # every call reached one of the two functions.
      require p.num("trials") == RaceTrials
      require p.num("unbound_before") == RaceTrials
      require p.num("lazy_setup") == RaceTrials
      require p.num("worker_calls_other") == 0
      raceVerdict(p, RaceTrials)

    test "a first call racing the patch never overwrites it (dispatch_table.nim translation unit)":
      let p = raceResult(agentComposition = false, RaceTrials)
      # Setup, read before each trial starts: every trial began with an
      # unbound slot in an image the loader had set up for lazy binding, and
      # every call reached one of the two functions.
      require p.num("trials") == RaceTrials
      require p.num("unbound_before") == RaceTrials
      require p.num("lazy_setup") == RaceTrials
      require p.num("worker_calls_other") == 0
      raceVerdict(p, RaceTrials)

    test "a lazy binding parked part-way never overwrites the patch (agent translation unit)":
      let p = raceResult(agentComposition = true, SlowTrials, slowSymbolName())
      require p.num("trials") == SlowTrials
      require p.num("unbound_before") == SlowTrials
      require p.num("lazy_setup") == SlowTrials
      require p.num("worker_calls_other") == 0
      raceVerdict(p, SlowTrials)

    test "a lazy binding parked part-way never overwrites the patch (dispatch_table.nim translation unit)":
      let p = raceResult(agentComposition = false, SlowTrials, slowSymbolName())
      require p.num("trials") == SlowTrials
      require p.num("unbound_before") == SlowTrials
      require p.num("lazy_setup") == SlowTrials
      require p.num("worker_calls_other") == 0
      raceVerdict(p, SlowTrials)
else:
  suite "integration_hcr_linux_got_plt_patch_is_quiesced_against_lazy_binding":
    test "the ELF .got.plt quiescence gate is linux-x86_64-only":
      skip("the ELF .got.plt rewriter's quiescence exists only on Linux x86_64")
