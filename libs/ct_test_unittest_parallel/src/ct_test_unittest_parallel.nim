## ct_test_unittest_parallel — Tier-1 "Standard" binary-runner
## protocol shim around ``std/unittest``.
##
## In a classic build (see "A test-only build" below for the other kind) it
## gives a test binary this command-line protocol, which a test runner uses
## to list a binary's tests and run them one at a time:
##
## * ``--list`` — print one ``<suite>::<test>`` per line, exit 0
## * ``--list-json`` — print a JSON catalog (``tests`` array with
##   ``name``, ``suite``, ``file``, ``line``), exit 0
## * ``--run "<suite>::<test>"`` — run a single test, exit 0/1/2
##   (pass/fail/skip)
##
##   A test's name carries every suite it is declared in, outermost first:
##   ``outer::inner::t`` for a test in suite ``inner`` inside suite
##   ``outer``, as the ``test/2`` protocol's qualified names do; in the
##   catalog, ``suite`` is that whole path (``outer::inner``). A test
##   outside every suite is ``::<test>``. ``std/unittest`` has no way to
##   declare a test expected to fail, so nothing here reports one.
## * ``$NIMTEST_RESULT_FILE`` — if set, write JSON results
##   (``status``, ``duration_ms``, ``checkpoints``, ``exception``, and
##   ``skipReason`` when a case used the reason-carrying ``skip``)
##   before exiting. ``skipReason`` is present only when non-empty, so
##   consumers must tolerate its absence.
## * default (no protocol flag) — behave EXACTLY like ``std/unittest``:
##   run every registered test sequentially with the standard console
##   formatter.
##
## The shim is implemented by overriding ``suite`` and ``test``
## templates so registration happens at module-init time. The overrides
## fall through to ``std/unittest`` for execution in the default mode,
## and short-circuit (record only, no execution) in ``--list`` /
## ``--list-json`` mode.
##
## Backward compatibility:
##
## * Test files that ``import ct_test_unittest_parallel`` get the full
##   ``std/unittest`` surface re-exported (``check``, ``expect``,
##   ``setup``, ``teardown``, ``skip``, ``require``, ``fail``, …).
##   Only ``suite`` and ``test`` are shadowed by our overrides; in the
##   default mode they delegate straight to ``std/unittest``.
## * Tests that ``import std/unittest`` directly (without going through
##   this library) are completely unaffected — the protocol surface
##   only attaches to binaries that explicitly link this module.
##
## Coexistence with the protocol-carrying ``std/unittest``
## ------------------------------------------------------
##
## Since the codetracer-nim fork landed the same Tier-1 protocol inside
## ``std/unittest`` itself, this shim is no longer the only thing in the
## process that answers ``--list`` / ``--list-json``. ``std/unittest``'s
## own ``suite`` template calls its ``ensureProtocolExitProc``, so the
## moment a shim-linked binary expands ONE suite the stdlib installs an
## exit hook that will emit a catalog of everything IT registered.
##
## The two implementations must therefore not both emit. Because the
## shim's ``test`` override registers only into ``gRegistry``, the
## stdlib's registry stays empty, and an unguarded run printed an empty
## stdlib catalog followed by the shim's populated one — two JSON
## documents on stdout, which no consumer can parse, and which silently
## demoted every shim-linked binary to whole-binary execution in
## ``repro_test_runner``.
##
## The shim stays the single emitter, and it wins by *registration
## order*. ``std/exitprocs`` runs hooks LIFO, and ``quit`` from inside a
## hook terminates the process without running the ones still queued
## behind it. ``std/unittest`` installs its hook from inside its
## ``suite`` template, i.e. before the suite body expands; the shim
## therefore defers its own ``addExitProc`` to the first ``test``
## expansion — which is inside that body, hence strictly later, hence
## strictly first to run. It emits the catalog and quits, and the
## stdlib hook never fires.
##
## One more ordering hazard: a ``test`` outside any suite, ahead of the
## first ``suite``, queues the shim's hook before ``std/unittest`` queues
## its own, so the shim queues it once more from inside the first suite
## body (``requeueProtocolExitHook``).
##
## ``--run`` needs no such care: it is the shim's hook that writes
## ``$NIMTEST_RESULT_FILE`` and picks the 0/1/2 exit code, and quitting
## first only makes that more certain.
##
## The program's arguments belong to another
## ------------------------------------------
##
## The flags above are read only when the first argument is not another's:
## an Executable Protocol Note invocation (``--exec-protocol=<id>``,
## https://github.com/metacraft-labs/nim-exec-protocols) or nim-entrypoints'
## run-time selector (``--entrypoint=<name>``, a bare ``--entrypoint``, or
## ``--entrypoint <name>``; https://github.com/metacraft-labs/nim-entrypoints).
## The shim then reads none of its flags, queues no exit hook and leaves
## standard output alone.
##
## * In a program built with nim-entrypoints such a command line is
##   nim-entrypoints'. Put the shim's ``suite`` / ``test`` in a ``tests:``
##   block: nim-entrypoints lists them, answers the ``test/2`` protocol for
##   them and guards each for ``--run-exact``, and the shim's ``suite`` /
##   ``test`` behave exactly as ``std/unittest``'s, which takes the filters
##   nim-entrypoints hands a test framework.
## * In a classic program without nim-entrypoints such a command line is
##   not addressed to the program: it has no entry selector and answers no
##   protocol. The shim's first ``suite`` or ``test`` to run, before any
##   test runs, then says so on standard error, naming the two things a
##   test-only build needs (the define ``-d:entrypoint=tests`` and the
##   adapter import ``--import:unittest_entry``), writes no answer file,
##   and ends the process with exit code 64 (a usage error), which a caller
##   reads as no answer, never as a pass. Module code ahead of that point
##   has run by then.
##
## Whether nim-entrypoints is in the program is decided where each
## ``suite`` / ``test`` is written: nim-entrypoints' ``tests:`` block needs
## its module imported there.
##
## A test-only build
## -----------------
##
## The shim answers no protocol itself, in any build. In a test-only build
## the one that answers is ``std/unittest``'s tests entry, which writes the
## note naming its protocol. With the codetracer Nim fork's ``std/unittest``
## (https://github.com/metacraft-labs/nim, branch ``codetracer``,
## ``lib/pure/unittest.nim``, "The ``test/1`` protocol"), a program built
## ``-d:entrypoint=tests`` is a *test-only* build: the program is a test
## program and nothing else, ``std/unittest`` owns its arguments, answers the
## ``test/1`` protocol of the Executable Protocol Note and carries the note
## that says so, and runs each test where it is declared, as a classic build
## does, skipping the tests a ``test/1`` invocation does not select. In such a
## build the shim's ``suite`` and ``test`` ARE ``std/unittest``'s, with no
## ``block`` and no wrapping, so the program has one tests entry, the one
## ``std/unittest`` defines. The shim reads no argument, answers nothing,
## writes no note of its own, installs no exit hook and keeps no registry;
## none of the flags above is the shim's in that build. ``std/unittest``
## answers ``test/1`` and its own classic command line for the shim's tests,
## and names them as ``test/1`` does: ``<package>::<module>::<suite>::<name>``,
## after the module of the test's body, with one suite part for each
## enclosing suite, outermost first. A test-only program that also enables
## an entry of nim-entrypoints stops compiling, naming both entries: the
## tests entry of a test-only ``std/unittest`` program cannot be combined
## with another. Build such a program with ``-d:entrypoint=main,tests``,
## where ``std/unittest`` is classic, or keep its ``std/unittest`` tests in a
## test program of their own.
##
## The build is test-only exactly when that ``std/unittest`` declares its
## test-only marker, the constant ``unittestTestOnly``, which it does in a
## test-only build alone; ``StdUnittestTestOnly`` says so. Every other
## build, and every build against a ``std/unittest`` without the marker
## (stock Nim, or the fork before it had one), is classic, as above: such a
## binary carries no note and answers no protocol, so a tool runs it whole.
## ``registeredTests`` and ``currentProtocolMode`` belong to the classic
## build.
##
## The fork's tests entry answers the earlier ``test/1``, not ``test/2``,
## which is now the only test protocol; a tool that reads its note
## (reprobuild's ``runPerTest``, for one) finds no test protocol there and
## runs the binary whole, which runs every test.

# Import this leaf before ``std/unittest``: its module initialiser preserves the
# real stdout before the protocol-carrying fork redirects descriptor 1.
from ct_test_unittest_parallel/protocol_output import writeShimProtocolLine,
  firstArgumentIsForAnother, refuseNotAddressed

import std/[exitprocs, json, os, strutils, times]
import std/unittest as stdUnittest
# ``skip`` joins ``suite``/``test`` as an override rather than a
# re-export: the shim writes ``$NIMTEST_RESULT_FILE`` from its own
# formatter, and the reason a case passes to ``skip`` is otherwise
# recorded in a private ``std/unittest`` threadvar the shim cannot
# read. Overriding is what lets the shim's result document carry the
# same ``skipReason`` the protocol-carrying ``std/unittest`` emits.
export stdUnittest except suite, test, skip

const StdUnittestTestOnly* = declared(stdUnittest.unittestTestOnly)
  ## Whether this is a test-only build, as ``std/unittest`` declares it (see
  ## "A test-only build" in the module header): the shim's ``suite`` and
  ## ``test`` are then ``std/unittest``'s, and the shim reads no argument.
  ## Decided by the marker ``std/unittest`` declares, so the shim and
  ## ``std/unittest`` cannot disagree on the mode.

var
  gSkipReason* {.threadvar.}: string
    ## Reason recorded by the ``skip`` override below and read back by
    ## ``testEnded``. It is a module global rather than a formatter
    ## field because ``skip`` expands inside the *test body*, which has
    ## no handle on the active formatter. Exported so the template can
    ## ``bind`` it from a foreign instantiation scope.

template skip*(reason = "") =
  ## ``std/unittest.skip``, plus capture of the reason.
  ##
  ## Signature-compatible with both the stock no-argument ``skip()``
  ## and the protocol-carrying fork's ``skip(reason = "")``, so every
  ## existing call site keeps working unchanged. The reason is stashed
  ## for ``testEnded`` and ends up in the result document, which is what
  ## makes a skip census say *why* rather than merely *that*.
  ##
  ## Status assignment and checkpoint clearing are delegated to
  ## ``std/unittest`` rather than reimplemented, so this cannot drift
  ## from the stdlib's notion of what a skip is. The ``compiles``
  ## branch keeps the shim usable against a stock ``std/unittest``
  ## whose ``skip`` takes no argument. In a test-only build
  ## ``std/unittest`` records the reason for its own answer.
  bind gSkipReason
  gSkipReason = reason
  when compiles(stdUnittest.skip(reason)):
    stdUnittest.skip(reason)
  else:
    stdUnittest.skip()

when StdUnittestTestOnly:
  # A test-only build: ``std/unittest`` lists, runs and answers. The two
  # templates hand it the user's own ``suite`` / ``test``, unwrapped, so a
  # test behaves exactly as one declared with ``std/unittest`` does: the
  # shim adds no scope of its own (no ``block``), ``std/unittest`` names a
  # test's module after the file its body comes from, which a template
  # argument keeps, and its catalog place is the declaration's.

  template suite*(suiteName, body: untyped) =
    ## ``std/unittest``'s ``suite``: its code runs once, where it stands
    ## (see "A test-only build" in the module header).
    stdUnittest.suite(suiteName, body)

  template test*(testName, body: untyped) =
    ## ``std/unittest``'s ``test``: it runs where it is declared, unless the
    ## invocation of its test protocol does not select it.
    stdUnittest.test(testName, body)

else:
  type
    TestEntry* = object
      ## Metadata for a single registered test case. Populated at module
      ## init time by the ``test`` template override.
      suite*: string
      name*: string
      file*: string
      line*: int

    ProtocolMode* = enum
      pmDefault       ## No protocol flag — run via std/unittest as usual.
      pmListPlain     ## --list — print one ``suite::test`` per line.
      pmListJson      ## --list-json — print the JSON catalog.
      pmRunOne        ## --run "<name>" — run a single named test.

    CapturedResult = object
      suite: string
      name: string
      status: stdUnittest.TestStatus
      checkpoints: seq[string]
      exception: string
      skipReason: string
        ## Human-readable reason recorded by ``skip(reason)``. Empty for a
        ## bare ``skip()`` and for every non-skipped outcome; the result
        ## file omits the ``skipReason`` key entirely when it is empty.
      durationMs: int
      started: float
      matched: bool
      inFlight: bool
        ## Set by ``testStarted``, cleared by ``testEnded``. Still set when
        ## the exit hook runs means the case left the process from inside
        ## its body — see ``abortedCaseResult``.
      failureSeen: bool
        ## ``failureOccurred`` fired for this case, i.e. a ``check``,
        ## ``require`` or ``fail`` failed.

    ProtocolFormatter = ref object of stdUnittest.OutputFormatter
      ## Custom formatter that captures pass/fail/skip results without
      ## printing the standard console output. Used in ``--run`` mode.
      current: CapturedResult
      currentSuite: string

    SilentFormatter = ref object of stdUnittest.OutputFormatter
      ## Drop-everything formatter used in ``--list`` / ``--list-json``
      ## mode so ``std/unittest``'s ``ensureInitialized`` cannot re-add
      ## the default console formatter and pollute the JSON output.

  var
    gProtocolMode {.threadvar.}: ProtocolMode
    gRegistry {.threadvar.}: seq[TestEntry]
    gRunFilter {.threadvar.}: string
    gCapturedResult {.threadvar.}: CapturedResult
    gProtocolInitialized {.threadvar.}: bool
    gProtocolExitHookQueued {.threadvar.}: bool
    gProtocolExitHookRequeued {.threadvar.}: bool
      ## ``requeueProtocolExitHook`` ran: the hook is queued again after the
      ## protocol-carrying ``std/unittest``'s own.
    gRunFormatter {.threadvar.}: ProtocolFormatter
      ## The formatter installed for ``--run``, kept so the exit hook can
      ## read a case that started and never reached ``testEnded``.

  proc currentProtocolMode*(): ProtocolMode =
    ## Return the active protocol mode for the current process. Resolved
    ## by parsing argv on first call.
    gProtocolMode

  proc registeredTests*(): seq[TestEntry] =
    ## Return the list of every test seen by the shim's ``suite``/``test``
    ## overrides up to this point. Populated incrementally as suite
    ## blocks expand at module-init time.
    gRegistry

  method suiteStarted*(formatter: ProtocolFormatter, suiteName: string) =
    formatter.currentSuite = suiteName

  method testStarted*(formatter: ProtocolFormatter, testName: string) =
    # Clear any reason left by a previously executed case so a bare
    # ``skip()`` can never inherit an earlier case's reason.
    gSkipReason = ""
    formatter.current = CapturedResult(
      suite: formatter.currentSuite,
      name: testName,
      status: stdUnittest.TestStatus.OK,
      checkpoints: @[],
      exception: "",
      skipReason: "",
      started: epochTime(),
      matched: true,
      inFlight: true)

  method failureOccurred*(formatter: ProtocolFormatter,
                         checkpoints: seq[string], stackTrace: string) =
    formatter.current.failureSeen = true
    for cp in checkpoints:
      formatter.current.checkpoints.add(cp)
    if stackTrace.len > 0 and formatter.current.exception.len == 0:
      # Heuristic: first non-empty line of the stack trace tends to be
      # the most useful summary. The full trace is left on stderr by the
      # standard formatter; protocol consumers can read it there.
      for line in stackTrace.splitLines():
        if line.strip().len > 0:
          formatter.current.exception = line.strip()
          break

  method testEnded*(formatter: ProtocolFormatter,
                   testResult: stdUnittest.TestResult) =
    formatter.current.inFlight = false
    formatter.current.status = testResult.status
    if testResult.status == stdUnittest.TestStatus.SKIPPED:
      formatter.current.skipReason = gSkipReason
    formatter.current.durationMs =
      int((epochTime() - formatter.current.started) * 1000)
    gCapturedResult = formatter.current

  method suiteEnded*(formatter: ProtocolFormatter) =
    formatter.currentSuite = ""

  proc detectProtocolMode(): ProtocolMode =
    ## Parse argv and decide the protocol mode. Stores the ``--run``
    ## filter in ``gRunFilter`` when applicable. Nothing is read when the
    ## first argument is another's (see "The program's arguments belong to
    ## another" in the module header).
    result = pmDefault
    if firstArgumentIsForAnother():
      return
    var i = 1
    while i <= paramCount():
      let p = paramStr(i)
      case p
      of "--list":
        return pmListPlain
      of "--list-json":
        return pmListJson
      of "--run":
        if i + 1 <= paramCount():
          gRunFilter = paramStr(i + 1)
        return pmRunOne
      else:
        if p.startsWith("--run="):
          gRunFilter = p[len("--run=") .. ^1]
          return pmRunOne
      inc i

  proc emitListPlain() =
    for entry in gRegistry:
      writeShimProtocolLine(entry.suite & "::" & entry.name)

  proc emitListJson() =
    var tests = newJArray()
    for entry in gRegistry:
      var node = newJObject()
      node["name"] = %(entry.suite & "::" & entry.name)
      node["suite"] = %entry.suite
      node["file"] = %entry.file
      node["line"] = %entry.line
      tests.add(node)
    var doc = newJObject()
    doc["tests"] = tests
    var summary = newJObject()
    summary["total"] = %gRegistry.len
    doc["summary"] = summary
    writeShimProtocolLine(doc.pretty())

  proc writeResultFile(path: string; status: string;
                       durationMs: int; checkpoints: seq[string];
                       exception: string;
                       skipReason: string = "") =
    var doc = newJObject()
    doc["status"] = %status
    doc["duration_ms"] = %durationMs
    var cps = newJArray()
    for cp in checkpoints:
      cps.add(%cp)
    doc["checkpoints"] = cps
    if exception.len > 0:
      doc["exception"] = %exception
    else:
      doc["exception"] = newJNull()
    if skipReason.len > 0:
      doc["skipReason"] = %skipReason
    try:
      writeFile(path, doc.pretty())
    except CatchableError:
      discard  # best-effort

  proc statusToString(s: stdUnittest.TestStatus): string =
    case s
    of stdUnittest.TestStatus.OK: "PASS"
    of stdUnittest.TestStatus.FAILED: "FAIL"
    of stdUnittest.TestStatus.SKIPPED: "SKIP"

  proc statusToExitCode(s: stdUnittest.TestStatus): int =
    case s
    of stdUnittest.TestStatus.OK: 0
    of stdUnittest.TestStatus.FAILED: 1
    of stdUnittest.TestStatus.SKIPPED: 2

  proc abortedCaseResult(current: CapturedResult): CapturedResult =
    ## The result of a case that left the process from inside its body.
    ##
    ## ``std/unittest``'s ``require`` is ``check`` with ``abortOnError``
    ## forced on, and a failed check under ``abortOnError`` ends in
    ## ``fail``'s ``quit(1)`` — AFTER it has reported the failure (and its
    ## checkpoints) to ``failureOccurred``, but from inside the body, so
    ## the ``finally`` that calls ``testEnded`` never runs: ``quit`` does
    ## not unwind. A ``quit`` written in the body takes the same exit.
    ## Either way ``gCapturedResult`` was never filled, and the hook used to
    ## report the case as "test not found" — a case that ran, recorded
    ## checkpoints and failed, described as one that did not exist.
    ##
    ## Always FAIL, whatever code the body quit with: the case did not
    ## finish, so no verdict it might have reached exists.
    result = current
    result.status = stdUnittest.TestStatus.FAILED
    result.inFlight = false
    result.durationMs = int((epochTime() - current.started) * 1000)
    if current.failureSeen:
      # ``check`` records ``<file>(<line>, <col>): Check failed: <expr>``
      # first, then one checkpoint per operand value; name the condition.
      var failedCheck = ""
      for cp in current.checkpoints:
        if ": Check failed: " in cp:
          failedCheck = cp
      result.exception = "require failed (a failed check aborted the " &
        "process before the case ended)" &
        (if failedCheck.len > 0: ": " & failedCheck else: "")
    else:
      # ``checkpoint`` text is held in a private ``std/unittest`` threadvar
      # until a failure reports it, so a bare ``quit`` leaves none to read.
      result.exception = "the case exited the process (quit) before it " &
        "ended; checkpoints not attached to a failure are not recoverable"

  proc handleProtocolExit() {.noconv.} =
    ## Exit hook installed for every protocol mode. Dispatches to the
    ## per-mode output emission and quits with the right code.
    ##
    ## Every branch ends in ``quit``. That is load-bearing, not just
    ## tidy: it is what stops the protocol-carrying ``std/unittest``'s
    ## own exit hook — queued behind this one — from appending a second
    ## payload. See the module header.
    case gProtocolMode
    of pmDefault:
      discard
    of pmListPlain:
      emitListPlain()
      quit(0)
    of pmListJson:
      emitListJson()
      quit(0)
    of pmRunOne:
      let resultFile = getEnv("NIMTEST_RESULT_FILE")
      var captured = gCapturedResult
      if gRunFormatter != nil and gRunFormatter.current.inFlight:
        # Checked before ``matched``: under a suite-wide filter an EARLIER
        # case may have ended normally, and its result must not stand in
        # for the one that aborted.
        captured = abortedCaseResult(gRunFormatter.current)
      if not captured.matched:
        # Requested test did not run — exit non-zero with a clear error.
        if resultFile.len > 0:
          writeResultFile(resultFile, "FAIL", 0,
            @["test not found: " & gRunFilter],
            "test not found")
        stderr.writeLine "ct_test_unittest_parallel: test not found: " &
          gRunFilter
        quit(1)
      if resultFile.len > 0:
        # Emit the reason the case itself supplied via ``skip(reason)``.
        # A bare ``skip()`` carries none, and the writer then omits the
        # ``skipReason`` key entirely rather than inventing the
        # content-free placeholder this used to write for every skip.
        writeResultFile(resultFile, statusToString(captured.status),
                        captured.durationMs, captured.checkpoints,
                        captured.exception, captured.skipReason)
      quit(statusToExitCode(captured.status))

  proc queueProtocolExitHook*() =
    ## Install ``handleProtocolExit`` — but deliberately LATE, on the
    ## first ``test`` expansion rather than at module init.
    ##
    ## ``std/exitprocs`` runs hooks LIFO, and the protocol-carrying
    ## ``std/unittest`` installs its own hook from inside its ``suite``
    ## template, i.e. before the suite body expands. Registering here —
    ## from inside that body — therefore puts this hook *after* the
    ## stdlib's in registration order and *before* it in execution order,
    ## which is what lets ``handleProtocolExit``'s ``quit`` stop the
    ## stdlib from appending a second payload.
    ##
    ## Registering at module-init time instead would invert the order and
    ## reintroduce the double emission. Idempotent; a no-op outside a
    ## protocol mode.
    if gProtocolMode == pmDefault or gProtocolExitHookQueued:
      return
    gProtocolExitHookQueued = true
    addExitProc(handleProtocolExit)

  proc requeueProtocolExitHook*() =
    ## Queue ``handleProtocolExit`` once more, from inside the first
    ## ``suite`` body, when the shim queued it before any suite.
    ##
    ## The protocol-carrying ``std/unittest`` queues its own hook from its
    ## first ``suite`` (in a listing mode the shim never expands
    ## ``std/unittest``'s ``test``). A ``test`` declared outside any suite
    ## ahead of the first ``suite`` queues the shim's hook earlier than
    ## that, so ``std/unittest``'s ran first and printed its own, empty,
    ## catalog ahead of the shim's: two documents on stdout. Queued again
    ## here, after ``std/unittest``'s, the shim's hook runs first and its
    ## ``quit`` stops the other. Running it twice cannot happen: every
    ## branch that emits ends in ``quit``.
    if gProtocolMode == pmDefault or gProtocolExitHookRequeued:
      return
    gProtocolExitHookRequeued = true
    if gProtocolExitHookQueued:
      addExitProc(handleProtocolExit)

  proc initProtocol*() =
    ## Initialize the protocol shim. Runs once at module-init time.
    ## Safe to call multiple times.
    if gProtocolInitialized:
      return
    gProtocolInitialized = true
    gProtocolMode = detectProtocolMode()

    case gProtocolMode
    of pmDefault:
      discard
    of pmListPlain, pmListJson:
      # In list mode, we don't want std/unittest to execute any test
      # body. The ``test`` template override checks ``gProtocolMode`` and
      # skips body execution; we still need to suppress the default
      # console formatter so stdout stays clean for JSON output. Install
      # a SilentFormatter so ``ensureInitialized`` cannot re-add the
      # default console formatter when ``suite``'s body fires
      # ``suiteStarted`` / ``suiteEnded``.
      stdUnittest.disableParamFiltering()
      stdUnittest.resetOutputFormatters()
      stdUnittest.addOutputFormatter(SilentFormatter())
    of pmRunOne:
      stdUnittest.disableParamFiltering()
      stdUnittest.resetOutputFormatters()
      gRunFormatter = ProtocolFormatter()
      stdUnittest.addOutputFormatter(gRunFormatter)

  # Initialize protocol mode as soon as the module is loaded. Module
  # init runs before any ``suite``/``test`` top-level blocks in importing
  # modules, so this hook installs in time.
  initProtocol()

  template suite*(suiteName, body: untyped) =
    ## ``suite`` override — exposes ``testSuiteName`` so nested ``test``
    ## overrides can read the current suite, and delegates to
    ## ``std/unittest.suite`` for execution / output.
    ##
    ## Pattern matches std/unittest's contract: nested ``test`` calls
    ## read ``testSuiteName`` to know which suite they belong to. We
    ## inject our own copy at the OUTER block scope so the registry
    ## records the suite even in list mode (where the inner
    ## ``std/unittest.suite`` body never runs).
    ##
    ## It also keeps the path of the enclosing suites, outermost first, in
    ## ``ctpSuitePath``, which the nested ``test`` names its test after
    ## (``std/unittest``'s own ``suite`` injects a ``testSuiteName`` of the
    ## innermost suite alone, which shadows ours inside its body).
    bind requeueProtocolExitHook, refuseNotAddressed
    block:
      # A classic program without nim-entrypoints refuses a command line
      # that is not addressed to it, before any test runs (see "The
      # program's arguments belong to another" in the module header).
      when not (declared(selectedEntry) or declared(frameworkArgs)):
        refuseNotAddressed()
      let ctpParentSuitePath = when declared(ctpSuitePath): ctpSuitePath
                               else: ""
      let ctpSuitePath {.inject, used.} =
        if ctpParentSuitePath.len > 0: ctpParentSuitePath & "::" & suiteName
        else: suiteName
      let testSuiteName {.inject, used.} = suiteName
      stdUnittest.suite(suiteName):
        # After std/unittest's ``suite`` queued its exit hook; see
        # ``requeueProtocolExitHook``.
        requeueProtocolExitHook()
        body

  template test*(testName, body: untyped) =
    ## ``test`` override — records the test in the protocol registry,
    ## then delegates to ``std/unittest.test`` in the modes where the
    ## body should actually run.
    bind gRegistry, gProtocolMode, gRunFilter, TestEntry,
      queueProtocolExitHook, refuseNotAddressed
    block:
      when not (declared(selectedEntry) or declared(frameworkArgs)):
        # As in ``suite``: before this test runs.
        refuseNotAddressed()
      # Must run before anything else in the expansion: it is the
      # relative registration order against std/unittest's own exit hook
      # that decides which implementation gets to emit.
      queueProtocolExitHook()
      let ctpInfo = instantiationInfo()
      # Every enclosing suite, outermost first (see ``suite``).
      let ctpSuite = when declared(ctpSuitePath): ctpSuitePath else: ""
      gRegistry.add(TestEntry(
        suite: ctpSuite,
        name: testName,
        file: ctpInfo.filename,
        line: ctpInfo.line))
      case gProtocolMode
      of pmListPlain, pmListJson:
        discard  # registration only — do not execute the body.
      of pmRunOne:
        let want = gRunFilter
        let fq = ctpSuite & "::" & testName
        if want == fq or want == testName or
            want == ctpSuite & "::" or
            (want == "" and testName != ""):
          # The protocol-carrying ``std/unittest`` reads the same ``--run``
          # and runs only the case whose ``<suite>::<test>`` is exactly the
          # one named, taking ``<suite>`` from the ``testSuiteName`` in
          # scope, which its own ``suite`` sets to the innermost suite. So
          # the whole path is put in scope here, and a nested case named as
          # ``--list`` names it runs under that ``std/unittest`` too.
          block:
            let testSuiteName {.inject, used.} = ctpSuite
            stdUnittest.test(testName, body)
      of pmDefault:
        stdUnittest.test(testName, body)
