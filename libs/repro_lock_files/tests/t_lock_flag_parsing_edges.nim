## `--lock` parsing at its edges, and the invocation's active bindings.
##
## The scenario cases in `t_cli_binding_forms.nim` cover the four grammar
## rules. These cover the details the `binding` module promises around them:
##
##   * the name list before the FIRST `=` is comma-separated, padded names are
##     trimmed and empty entries skipped, so a path may itself contain `=`;
##   * `boundNames` reports every bound name, sorted;
##   * an unknown name's error lists what is in scope and suggests the closest
##     declared name;
##   * a duplicate's error names the FIRST binding and the second;
##   * the bindings recorded for the invocation are the ones the build path
##     resolves through, and a reset returns every name to `default`'s lock.
##
## ## Test-double policy: NO mocks, doubles, or fakes
##
## `applyLockFlag` is the real parser the CLI's `--lock` arm calls, and
## `activeLockFilePath` is the real resolution the build path reads.

import std/[strutils, unittest]

import repro_lock_files

const
  HostTools = "hostTools"
  TargetRuntime = "targetRuntime"

proc workspace() =
  resetLockFileDeclarations()
  resetActiveLockBindings()
  discard declareLockFile(TargetRuntime, description = "Everything we ship.")

proc bindingError(flags: varargs[string]): string =
  var b = initLockBindings()
  try:
    for f in flags: b.applyLockFlag(f)
  except LockFileError as e:
    return e.msg
  ""

suite "--lock parsing edges":

  setup:
    workspace()

  teardown:
    resetActiveLockBindings()
    resetLockFileDeclarations()

  test "padded names in the list are trimmed":
    var b = initLockBindings()
    b.applyLockFlag(" hostTools , targetRuntime =locks/native.lock")
    check b.resolvedPathFor(HostTools) == "locks/native.lock"
    check b.resolvedPathFor(TargetRuntime) == "locks/native.lock"

  test "empty entries in the list are skipped":
    var b = initLockBindings()
    b.applyLockFlag("hostTools,,targetRuntime,=locks/native.lock")
    check b.boundNames() == @[HostTools, TargetRuntime]

  test "the split is on the FIRST `=`, so a path may contain `=`":
    var b = initLockBindings()
    b.applyLockFlag("targetRuntime=locks/arch=aarch64.lock")
    check b.resolvedPathFor(TargetRuntime) == "locks/arch=aarch64.lock"

  test "bound names are reported sorted":
    var b = initLockBindings()
    b.applyLockFlag("targetRuntime=locks/target.lock")
    b.applyLockFlag("hostTools=locks/host.lock")
    check b.boundNames() == @[HostTools, TargetRuntime]

  test "an unknown name's error lists the scope and suggests the closest":
    let msg = bindingError("targetRuntme=locks/target.lock")
    checkpoint(msg)
    check msg.startsWith("unknown lock file `targetRuntme`\n" &
      "  --lock targetRuntme=locks/target.lock\n")
    check "\n    " & TargetRuntime & "  (declared)\n" in msg
    check "did you mean `" & TargetRuntime & "`?" in msg

  test "a duplicate's error names the first binding and the second":
    let msg = bindingError("targetRuntime=locks/first.lock",
      "targetRuntime=locks/second.lock")
    checkpoint(msg)
    check "  first:  locks/first.lock\n" in msg
    check "  second: locks/second.lock\n" in msg

suite "--lock: the invocation's active bindings":

  setup:
    workspace()

  teardown:
    resetActiveLockBindings()
    resetLockFileDeclarations()

  test "recorded bindings are what the build path resolves through":
    var b = initLockBindings()
    b.applyLockFlag("targetRuntime=locks/target.lock")
    setActiveLockBindings(b)
    check activeLockBindings().boundNames() == @[TargetRuntime]
    check activeLockFilePath(TargetRuntime) == "locks/target.lock"
    # An unbound name follows `default`, which is itself unbound here.
    check activeLockFilePath(HostTools) == ""

  test "a reset returns every name to `default`'s lock":
    var b = initLockBindings()
    b.applyLockFlag("targetRuntime=locks/target.lock")
    setActiveLockBindings(b)
    resetActiveLockBindings()
    check activeLockBindings().boundNames().len == 0
    check activeLockFilePath(TargetRuntime) == ""
