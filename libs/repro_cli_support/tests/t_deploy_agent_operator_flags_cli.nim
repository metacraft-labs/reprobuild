## `repro deploy-agent --operator-plan` / `--operator-apply <plan-digest>`:
## the command surface's refusals (ReproOS Add-On Mode §10.1, operator
## decision Q16). The library test
## (`repro_addon/tests/t_addon_operator_reviews_and_applies_an_agent_manifest`)
## grades the plan and the apply; the VM gate
## `e2e_addon_operator_applies_a_refused_agent_manifest` runs them as root
## on an add-on host. This one grades what is refused before anything is
## read: both flags together, an empty or malformed digest, and a caller
## that is not root -- each exit 2, with the reason on stderr, and the
## agent's state directory never created.
##
## The command runs through the dispatcher the engine uses, in this
## process, with stdout and stderr redirected to files for the duration.
##
## Mocks: none.

import repro_test_support/binary_cache_route
import repro_test_support/reasoned_skip
import std/[os, strutils, tempfiles, unittest]
import std/posix

import repro_cli_support/deploy_agent

proc withOutputTo(outPath, errPath: string; body: proc()) =
  stdout.flushFile()
  stderr.flushFile()
  let saved = [dup(1), dup(2)]
  for (fd, path) in [(1.cint, outPath), (2.cint, errPath)]:
    let f = posix.open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert f >= 0
    discard dup2(f, fd)
    discard posix.close(f)
  try:
    body()
  finally:
    stdout.flushFile()
    stderr.flushFile()
    discard dup2(saved[0], 1)
    discard dup2(saved[1], 2)
    discard posix.close(saved[0])
    discard posix.close(saved[1])

suite "repro deploy-agent --operator-plan / --operator-apply":
  let root = createTempDir("repro-operator-flags-", "")
  let state = root / "agent-state"
  let outPath = root / "stdout.txt"
  let errPath = root / "stderr.txt"
  writeFile(root / "signers", "")
  let common = @["--target", "rpi2", "--manifest", root / "m.rdm",
                 "--allowed-signers", root / "signers", "--state-dir", state]
  let digest = repeat("0123456789abcdef", 2)

  proc run(args: seq[string]): tuple[code: int; err: string] =
    var code = -1
    withOutputTo(outPath, errPath, proc() =
      code = runDeployAgentCommand(common & args))
    (code, readFile(errPath))

  test "the two flags together are refused":
    let r = run(@["--operator-plan", "--operator-apply", digest])
    checkpoint(r.err)
    check r.code == 2
    check "mutually exclusive" in r.err
    check not dirExists(state)

  test "an empty or malformed digest is refused":
    for d in ["", " ", "XYZ", digest.toUpperAscii(), digest[0 ..< 31],
              digest & "0", "g" & digest[1 .. ^1]]:
      let r = run(@["--operator-apply=" & d])
      checkpoint(d & " -> " & r.err)
      check r.code == 2
      check "--operator-apply" in r.err
      check not dirExists(state)

  test "a caller that is not root is refused before anything is read":
    if geteuid() == 0:
      skip("run as root: the refusal for a caller that is not root " &
        "cannot be observed")
    else:
      for args in [@["--operator-plan"], @["--operator-apply", digest]]:
        let r = run(args)
        checkpoint($args & " -> " & r.err)
        check r.code == 2
        check "as root" in r.err
        check not dirExists(state)

  test "negative control: the same flags without an operator mode reach the tick":
    # Without either flag the command goes on to read the allowed signers
    # and run a tick, which records its outcome in the state directory:
    # the refusals above are the operator flags' own, not a malformed
    # command line.
    let r = run(@[])
    checkpoint(r.err)
    check dirExists(state)
    removeDir(state)

  removeDir(root)
