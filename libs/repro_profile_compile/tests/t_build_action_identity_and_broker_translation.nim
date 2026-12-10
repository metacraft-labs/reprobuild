## The declared identity of build-action and profile-compile edges, and the
## translation between the build engine and the privileged-operation broker.
##
## Pinned here, each through the exported procedure a caller uses:
##
##   * an output that resolves outside the edge's working directory
##     (`../x`) is not a cache-substitutable output of that edge;
##   * an apply publishes its built outputs only when it was explicitly
##     opted in (`REPRO_APPLY_PUBLISH`), even on a host holding a keypair;
##   * the profile-compile weak fingerprint moves with the C compiler;
##   * the build-action fingerprint moves with the declared outputs;
##   * the apply's engine config leaves present outputs alone on a cache hit;
##   * an engine request's argv is split into the broker's executable and
##     its arguments, and an applied or no-op dispatch is reported as success.
##
## Pure, in-process cases: no processes are started and no cache is reached.

import std/[os, unittest]

import repro_build_engine
import repro_elevation
import repro_hash
import repro_profile
import repro_profile_compile
import repro_profile_compile/binary_cache_build_actions

proc edgeIn(cwd: string; outputs: seq[string]): ProfileBuildAction =
  ProfileBuildAction(id: "edge", argv: @["/bin/true"], cwd: cwd,
                     outputs: outputs, commandStatsId: "edge.stats",
                     cacheable: true)

proc scratchCwd(): string =
  ## A working directory path. Nothing is created: `outputRelPaths` only
  ## compares paths.
  getTempDir() / "identity-and-broker-translation" / "cwd"

const ApplyPublishVar = "REPRO_APPLY_PUBLISH"

template withApplyPublish(value: string; isSet: bool; body: untyped) =
  ## Run `body` with `REPRO_APPLY_PUBLISH` set to `value` (or unset), and
  ## put back whatever the caller's environment had afterwards.
  let hadBefore = existsEnv(ApplyPublishVar)
  let before = getEnv(ApplyPublishVar)
  if isSet:
    putEnv(ApplyPublishVar, value)
  else:
    delEnv(ApplyPublishVar)
  try:
    body
  finally:
    if hadBefore:
      putEnv(ApplyPublishVar, before)
    else:
      delEnv(ApplyPublishVar)

proc publisherConfig(): BuildActionCacheConfig =
  ## A host with a configured cache, an operator keypair and a publish
  ## endpoint: everything a publisher has except the apply's opt-in.
  BuildActionCacheConfig(configured: true, keypairOk: true,
                         publishEndpoint: "https://cache.invalid/publish",
                         keyPath: "/nonexistent/key",
                         certPath: "/nonexistent/cert")

suite "an output outside the edge's working directory is not substitutable":

  test "an output under the working directory is substitutable":
    let a = edgeIn(scratchCwd(), @["out.bin"])
    check outputRelPaths(a) == @["out.bin"]
    check isSubstitutable(a)

  test "an output one level above the working directory is not an output of it":
    let a = edgeIn(scratchCwd(), @["../escaped.bin"])
    check outputRelPaths(a).len == 0
    check not isSubstitutable(a)

  test "an output that climbs out after normalisation is not an output of it":
    check outputRelPaths(edgeIn(scratchCwd(), @["sub/../../up.bin"])).len == 0
    check outputRelPaths(edgeIn(scratchCwd(), @["../../far/away.bin"])).len == 0
    check outputRelPaths(edgeIn(scratchCwd(), @["../sibling/x.bin"])).len == 0

  test "an escaping output is dropped while the in-cwd outputs are kept":
    let a = edgeIn(scratchCwd(), @["../escaped.bin", "kept.bin"])
    check outputRelPaths(a) == @["kept.bin"]
    check isSubstitutable(a)

suite "an apply publishes only when it was opted in":

  test "a keypair and a configured cache alone do not make an apply publish":
    withApplyPublish("", isSet = false):
      check not shouldPublishBuildActionOutputs(publisherConfig())

  test "an opt-in value that is not a yes does not make an apply publish":
    withApplyPublish("0", isSet = true):
      check not shouldPublishBuildActionOutputs(publisherConfig())

  test "the opt-in on a host with a keypair and a cache publishes":
    # Positive control: the refusals above are about the opt-in, not about
    # a configuration that could never publish.
    withApplyPublish("1", isSet = true):
      check shouldPublishBuildActionOutputs(publisherConfig())

  test "the opt-in without a keypair does not publish":
    withApplyPublish("1", isSet = true):
      var cfg = publisherConfig()
      cfg.keypairOk = false
      check not shouldPublishBuildActionOutputs(cfg)

suite "the profile-compile weak fingerprint names the C compiler":

  test "two different C compilers give two different fingerprints":
    let gcc = profileCompileWeakFingerprint("/nix/a/bin/nim", "/bin/repro",
      "/s/profile-cache/k.profile-build", "/nix/gcc/bin/gcc")
    let clang = profileCompileWeakFingerprint("/nix/a/bin/nim", "/bin/repro",
      "/s/profile-cache/k.profile-build", "/nix/clang/bin/clang")
    check gcc != clang

  test "the same C compiler gives the same fingerprint":
    let first = profileCompileWeakFingerprint("/nix/a/bin/nim", "/bin/repro",
      "/s/profile-cache/k.profile-build", "/nix/gcc/bin/gcc")
    let second = profileCompileWeakFingerprint("/nix/a/bin/nim", "/bin/repro",
      "/s/profile-cache/k.profile-build", "/nix/gcc/bin/gcc")
    check first == second

  test "naming a C compiler moves the fingerprint off the unnamed one":
    let unnamed = profileCompileWeakFingerprint("/nix/a/bin/nim", "/bin/repro",
      "/s/profile-cache/k.profile-build")
    let named = profileCompileWeakFingerprint("/nix/a/bin/nim", "/bin/repro",
      "/s/profile-cache/k.profile-build", "/nix/gcc/bin/gcc")
    check unnamed != named

suite "the build-action fingerprint names the declared outputs":

  test "two edges that differ only in their outputs have different fingerprints":
    let a = edgeIn("/srv/apply", @["/srv/apply/a.bin"])
    let b = edgeIn("/srv/apply", @["/srv/apply/b.bin"])
    check buildActionFingerprintHex(a) != buildActionFingerprintHex(b)

  test "adding an output to an edge changes its fingerprint":
    let one = edgeIn("/srv/apply", @["/srv/apply/a.bin"])
    let two = edgeIn("/srv/apply", @["/srv/apply/a.bin", "/srv/apply/b.bin"])
    check buildActionFingerprintHex(one) != buildActionFingerprintHex(two)

  test "the same declaration gives the same fingerprint":
    let a = edgeIn("/srv/apply", @["/srv/apply/a.bin"])
    let again = edgeIn("/srv/apply", @["/srv/apply/a.bin"])
    check buildActionFingerprintHex(a) == buildActionFingerprintHex(again)

suite "the apply's engine config leaves present outputs alone on a cache hit":

  test "a cache hit with its outputs on disk is not rewritten":
    let cfg = applyBuildActionsEngineConfig(
      getTempDir() / "identity-and-broker-translation" / "build-cache", nil)
    check cfg.rebuildMissingOutputsOnCacheHit
    # The rest of the one-shot dispatch shape it documents.
    check cfg.maxParallelism == 1
    check cfg.bypassRunQuota

suite "an engine request reaches the broker as executable plus arguments":

  test "argv[0] is the executable and only the rest are its arguments":
    let req = ElevatedExecRequest(actionId: "split-argv",
      argv: @["/usr/bin/tool", "--flag", "value"],
      cwd: "/srv/apply", env: @["A=1"])
    let op = elevatedExecRequestToPrivilegedOperation(req)
    check op.kind == pokInlineExecCall
    check op.iecExecutable == "/usr/bin/tool"
    check op.iecArguments == @["--flag", "value"]
    check "/usr/bin/tool" notin op.iecArguments

  test "a request with only an executable has no arguments":
    let req = ElevatedExecRequest(actionId: "no-args",
      argv: @["/usr/bin/tool"], cwd: "", env: @[])
    let op = elevatedExecRequestToPrivilegedOperation(req)
    check op.iecExecutable == "/usr/bin/tool"
    check op.iecArguments.len == 0

suite "an applied or no-op dispatch is reported to the engine as success":

  test "an applied dispatch is ok with exit code zero":
    let res = dispatchResultToElevatedExecResult(DispatchResult(
      address: "applied", kind: pokInlineExecCall, outcome: doApplied,
      detail: "ran"))
    check res.ok
    check res.exitCode == 0

  test "a no-op dispatch is ok with exit code zero":
    let res = dispatchResultToElevatedExecResult(DispatchResult(
      address: "no-op", kind: pokInlineExecCall, outcome: doNoOp,
      detail: "already converged"))
    check res.ok
    check res.exitCode == 0

  test "an error dispatch is not ok":
    # Polarity control for the two cases above.
    let res = dispatchResultToElevatedExecResult(DispatchResult(
      address: "error", kind: pokInlineExecCall, outcome: doError,
      detail: "driver failed"))
    check not res.ok
    check res.exitCode == InfraApplyBrokerFailureExitCode
