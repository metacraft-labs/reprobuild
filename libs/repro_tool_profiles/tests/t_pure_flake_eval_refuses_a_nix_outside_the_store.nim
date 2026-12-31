## A PURE LOCKED FLAKE'S `nix-eval` EDGE IS REFUSED WHEN IT IS PLANNED, NOT
## AFTER THE BUILD, WHEN THE HOST'S NIX IS NOT A PROGRAM BELOW THE NIX STORE.
##
## The defect: on CI container runners `nix` on PATH is a wrapper script
## (`/usr/local/bin/nix`, which sets `NIX_REMOTE=daemon` and starts the
## host's client from the store). `hostNixExecutable` resolves links only, so
## it named the script, and `nixEvalEdges` planned a mode-1 edge that runs
## it. The engine accepts that edge's evidence only when its Nix is a
## `/nix/store` path (`isNixPureFlakeEvalEdge`, Edge-Derived-Identities.md
## §5.3), so it refused the edge it made itself when it graded the run,
## after everything before it had been built.
##
## What is asserted, against the real `nixEvalEdges`:
##   * a `nix` on PATH that is a script is refused at planning, with an
##     OSError that names the script, says it is a script and not below
##     `/nix/store`, and names the remedy (`REPRO_FOREIGN_ENV_NIX`). The
##     script logs every start: none of them is the edge's evaluation (only
##     the isolation probe, which planning runs, may start it);
##   * `REPRO_FOREIGN_ENV_NIX` naming the real client's store path is
##     planned as before: mode 1, the edge runs and declares that path;
##   * a `nix` on PATH that is a link into the store is planned as before,
##     by the store path the link reaches;
##   * `REPRO_FOREIGN_ENV_NIX` naming such a link is refused: the override is
##     used as given, and the message asks for the resolved path.
## A host that cannot isolate the evaluation re-evaluates it (mode 2), a
## fallback §5.3 specifies, and the script then is no reason to refuse.
##
## MOCK POLICY -- NO MOCKS of what is judged. The flake is a real directory
## (`default.nix`, `flake.nix`, `flake.lock`), the planner and the probe are
## the shipped ones, and the Nix behind the script and the link is the host's
## own. Nothing is evaluated or built and nothing is written to the store:
## planning only runs the isolation probe, a `nix eval --impure --expr` that
## lists `/proc/self/net/dev_snmp6`. The host's store is only read.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/nix_eval
import repro_core/nix_store_roots
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  LinuxOnlyReason = "[platform N/A] the probe and the container layout " &
    "measured are Linux ones"
  NoStoreNixReason = "[host N/A] the host's nix does not resolve to a " &
    "/nix/store path, so there is no real client to wrap or link to"

template withEnv(name, value: string; body: untyped) =
  ## Run `body` with `name` set to `value` ("" unsets it), then restore it.
  block:
    let had = existsEnv(name)
    let saved = getEnv(name)
    if value.len > 0: putEnv(name, value) else: delEnv(name)
    try:
      body
    finally:
      if had: putEnv(name, saved) else: delEnv(name)

proc flakeFixture(root: string): string =
  ## A pure locked flake, the stdlib's layout: its `default.nix` beside a
  ## `flake.nix` and a `flake.lock`. Not a checkout's root. Planning reads
  ## no more than that these exist.
  let dir = root / "tool"
  createDir(dir)
  writeFile(dir / "default.nix", "{ }\n")
  writeFile(dir / "flake.nix",
    "{ outputs = { self }: { }; }\n")
  writeFile(dir / "flake.lock",
    "{ \"nodes\": { \"root\": { } }, \"root\": \"root\", \"version\": 7 }\n")
  dir / "default.nix"

proc evalAction(edges: NixEvalEdges): BuildAction =
  for action in edges.actions:
    if action.id.startsWith("nix-eval."):
      return action
  raise newException(ValueError, "no nix-eval action among the edges")

when defined(linux):
  let realNix = block:
    # The host's own client, as the planner resolves it with the caller's
    # environment, before any case changes PATH or the override.
    var found = ""
    withEnv("REPRO_FOREIGN_ENV_NIX", ""):
      found = hostNixExecutable()
    found

suite "a pure flake's nix-eval edge needs a Nix below the store":

  test "a nix on PATH that is a script is refused before any edge runs":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if not realNix.startsWith("/nix/store/"):
        skip(NoStoreNixReason)
      else:
        let root = createTempDir("repro-t-nix-script-", "")
        defer: removeDir(root)
        let expression = flakeFixture(root)
        let bin = root / "bin"
        createDir(bin)
        let script = bin / "nix"
        let log = root / "nix-starts"
        # The container runners' layout: a script that sets the daemon and
        # starts the real client.
        writeFile(script, "#!/bin/sh\n" &
          "echo \"$*\" >> " & quoteShell(log) & "\n" &
          "export NIX_REMOTE=daemon\n" &
          "exec " & quoteShell(realNix) & " \"$@\"\n")
        setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
        var planned: NixEvalEdges
        var refusal = ""
        withEnv("REPRO_FOREIGN_ENV_NIX", ""):
          withEnv("PATH", bin & ":" & getEnv("PATH")):
            # The planner's own default: the host's nix, here the script.
            check hostNixExecutable() == script
            try:
              planned = nixEvalEdges(expression, root / "store")
            except OSError as err:
              refusal = err.msg
        checkpoint "refusal: " & refusal
        checkpoint "planned mode: " & $planned.mode
        let isolates = hostNixEvalIsolator(script).executable.len > 0
        checkpoint "the host isolates the evaluation: " & $isolates
        if not isolates:
          # §5.3's own fallback: re-evaluated on every build, by any Nix.
          check refusal.len == 0
          check planned.mode == nemReEvaluated
        else:
          check refusal.len > 0
          check script in refusal
          check "is a script" in refusal
          check "not below /nix/store" in refusal
          check "REPRO_FOREIGN_ENV_NIX" in refusal
          check "Remedy" in refusal
          # Nothing was planned, so nothing can run: no action exists.
          check planned.actions.len == 0
          # The script ran only for the probe, never as the edge's
          # evaluation (`eval --write-to`) or its fetch (`flake archive`).
          let starts = if fileExists(log): readFile(log) else: ""
          checkpoint "script starts: " & starts
          check "--write-to" notin starts
          check "flake archive" notin starts

  test "REPRO_FOREIGN_ENV_NIX naming the real client is planned as before":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if not realNix.startsWith("/nix/store/"):
        skip(NoStoreNixReason)
      elif hostNixEvalIsolator(realNix).executable.len == 0:
        skip("[host N/A] this host cannot isolate a pure evaluation, so " &
          "every flake is re-evaluated (§5.3) and mode 1 is not planned")
      else:
        let root = createTempDir("repro-t-nix-script-", "")
        defer: removeDir(root)
        let expression = flakeFixture(root)
        # A script stays first on PATH: the override wins over it.
        let bin = root / "bin"
        createDir(bin)
        writeFile(bin / "nix", "#!/bin/sh\nexit 97\n")
        setFilePermissions(bin / "nix", {fpUserRead, fpUserWrite, fpUserExec})
        var edges: NixEvalEdges
        withEnv("REPRO_FOREIGN_ENV_NIX", realNix):
          withEnv("PATH", bin & ":" & getEnv("PATH")):
            edges = nixEvalEdges(expression, root / "store")
        check edges.mode == nemPureFlake
        let eval = edges.evalAction()
        checkpoint $eval.argv
        check realNix in eval.argv
        check realNix in eval.inputs
        check (bin / "nix") notin eval.argv

  test "a nix on PATH that is a link into the store is planned as before":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if not realNix.startsWith("/nix/store/"):
        skip(NoStoreNixReason)
      elif hostNixEvalIsolator(realNix).executable.len == 0:
        skip("[host N/A] this host cannot isolate a pure evaluation, so " &
          "every flake is re-evaluated (§5.3) and mode 1 is not planned")
      else:
        let root = createTempDir("repro-t-nix-script-", "")
        defer: removeDir(root)
        let expression = flakeFixture(root)
        let bin = root / "bin"
        createDir(bin)
        createSymlink(realNix, bin / "nix")
        var edges: NixEvalEdges
        withEnv("REPRO_FOREIGN_ENV_NIX", ""):
          withEnv("PATH", bin & ":" & getEnv("PATH")):
            check hostNixExecutable() == realNix
            edges = nixEvalEdges(expression, root / "store")
        check edges.mode == nemPureFlake
        let eval = edges.evalAction()
        checkpoint $eval.argv
        check realNix in eval.argv
        check realNix in eval.inputs

  test "REPRO_FOREIGN_ENV_NIX naming a link into the store is refused":
    # The override is used as given, not resolved through links (a test
    # interposes a wrapper through it), so a profile link such as
    # ~/.nix-profile/bin/nix names a path outside the store. The message
    # says to name the resolved path.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if not realNix.startsWith("/nix/store/"):
        skip(NoStoreNixReason)
      elif hostNixEvalIsolator(realNix).executable.len == 0:
        skip("[host N/A] this host cannot isolate a pure evaluation, so " &
          "every flake is re-evaluated (§5.3) and mode 1 is not planned")
      else:
        let root = createTempDir("repro-t-nix-script-", "")
        defer: removeDir(root)
        let expression = flakeFixture(root)
        let link = root / "profile" / "bin" / "nix"
        createDir(link.parentDir)
        createSymlink(realNix, link)
        var refusal = ""
        withEnv("REPRO_FOREIGN_ENV_NIX", link):
          try:
            discard nixEvalEdges(expression, root / "store")
          except OSError as err:
            refusal = err.msg
        checkpoint "refusal: " & refusal
        check link in refusal
        check "REPRO_FOREIGN_ENV_NIX names" in refusal
        check "resolved path below /nix/store" in refusal
        check "readlink -f" in refusal

suite "the refusal's own rule":

  test "a store path is accepted, a script, a relative path and a " &
      "missing store file are not":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if not realNix.startsWith("/nix/store/"):
        skip(NoStoreNixReason)
      else:
        check nixPureFlakeEvalNixRefusal(realNix, "/x/default.nix") == ""
        let root = createTempDir("repro-t-nix-script-", "")
        defer: removeDir(root)
        let script = root / "nix"
        writeFile(script, "#!/bin/sh\n")
        let scripted = nixPureFlakeEvalNixRefusal(script, "/x/default.nix")
        check "is a script" in scripted
        check "/x/default.nix" in scripted
        check "resolved path below /nix/store" in scripted
        # What a user whose Nix is not in the store at all can do.
        check "/usr/bin/nix" in scripted
        check "nix profile install nixpkgs#nix" in scripted
        check "not an absolute path" in
          nixPureFlakeEvalNixRefusal("nix", "/x/default.nix")
        check "no such file" in nixPureFlakeEvalNixRefusal(
          "/nix/store/" & repeat('0', 32) & "-absent/bin/nix", "/x/default.nix")
