## ``repro stats --fleet ARGS`` is ``runquota stats --fleet ARGS``: the fleet
## store's reads are RunQuota's, and repro adds nothing to them.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * ``repro stats --fleet top --json`` prints exactly what
##   ``runquota stats --fleet top --json`` prints, and exits with its code.
##   The hub named here does not listen, so both answer ``hub-unreachable``
##   (exit 4): an absent instrument, never an empty answer. THE POSITIVE
##   CONTROL for the cases below. Mutation: the passthrough removed, so
##   repro's own parser refuses ``top`` as a view.
## * ``--fleet`` after the verb, and runquota's own flags (``--host``),
##   pass through unchanged.
## * A usage error of runquota's (``--all-users`` with ``--fleet``) keeps
##   runquota's exit code, 2, and its message.
## * ``repro stats`` without ``--fleet`` is still repro's own view, with
##   its ``store_status``. Mutation: every ``stats`` passed through.
##
## NO MOCKS: the shipped ``build/bin/repro`` and the real ``runquota`` CLI
## (``RUNQUOTA_BIN``, PATH, or a built ``RUNQUOTA_SRC`` checkout; a missing
## binary fails the test with that remedy).

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles,
    unittest]

import repro_test_support
from repro_core/process_streams import drainStream

proc repoRoot(): string = getCurrentDir()

proc publicReproBin(): string =
  ## SPELLED WITH THE LITERAL ``build/bin/repro`` so ``generate_test_edges``
  ## declares the engine-built binary as this test's input.
  requireBinary(repoRoot() / addFileExt("build/bin/repro", ExeExt),
    "reprobuild.apps.repro")

proc run(exe: string; args: seq[string]; env: StringTableRef):
    tuple[code: int, output, errors: string] =
  var p = startProcess(exe, args = args, env = env, options = {})
  defer: p.close()
  # Both answers are a few hundred bytes, so draining stdout first cannot
  # fill the stderr pipe.
  let output = drainStream(p.outputStream)
  let errors = drainStream(p.errorStream)
  (p.waitForExit(), output, errors)

suite "repro stats --fleet":
  test "passes through to runquota stats --fleet":
    let repro = publicReproBin()
    let runquota = requireRunQuotaCliBin(repoRoot())
    let dir = createTempDir("repro_stats_fleet_", "")
    defer: removeDir(dir)
    let config = dir / "config"
    createDir(config / "runquota")
    let tokenFile = config / "runquota" / "fleet-reader-token"
    writeFile(tokenFile, "rqfr_" & repeat("0", 64) & "\n")
    setFilePermissions(tokenFile, {fpUserRead, fpUserWrite})
    let env = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      env[key] = value
    env["RUNQUOTA_BIN"] = runquota
    env["XDG_CONFIG_HOME"] = config
    # Nothing listens on port 1 of loopback.
    env["RUNQUOTA_FLEET_HUB"] = "http://127.0.0.1:1"

    for words in [@["--fleet", "top", "--json"],
                  @["top", "--fleet", "--json"],
                  @["--fleet", "export", "--host", "build-1", "--json"]]:
      let direct = run(runquota, @["stats"] & words, env)
      let passed = run(repro, @["stats"] & words, env)
      checkpoint words.join(" ") & ": runquota " & $direct.code & " " &
        direct.output & direct.errors & " | repro " & $passed.code & " " &
        passed.output & passed.errors
      check passed.code == 4
      check passed.code == direct.code
      check passed.output == direct.output
      check parseJson(passed.output)["status"].getStr == "hub-unreachable"

    let refused = run(repro, @["stats", "--fleet", "top", "--all-users"], env)
    checkpoint refused.output & refused.errors
    check refused.code == 2
    check "--all-users" in refused.errors

    let own = run(repro, @["stats", "--json"], env)
    checkpoint own.output & own.errors
    check parseJson(own.output).hasKey("store_status")
