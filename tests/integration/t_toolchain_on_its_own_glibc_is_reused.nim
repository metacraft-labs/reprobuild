## An action whose declared tool runs on a glibc of its own is reused.
##
## io-mon trusts a C runtime only when its launcher lists it, by identity. It
## lists the runtime it runs on and the host system's by itself; a toolchain's
## own glibc it is told about by the engine (`repro_core/toolchain_runtimes`).
## Without that, every such capture is incomplete, the action is never reused,
## and the rest of the build stops looking for reuse too.
##
## THE FIXTURE is a small compiler stand-in, built with `nix-build`, whose
## interpreter and library path name ANOTHER nixpkgs glibc, fetched from the
## public cache by its store path. The dev shell's own gcc will not do. This
## test process is linked against the same glibc, so io-mon lists that one
## unasked and the test would pass without the engine's part. Fetched and not
## built, because only a glibc the public nixpkgs cache signed is listed: a
## copy built here (`private-glibc`, a project's own) is the negative case.
##
## No mocks: the real `runBuild`, action cache, monitor shim and Nix store.
## Both launch forms are run, the wrapped one (`--exempt-image`) and the hosted
## one (`FsSnoopRequest.exemptImages`).
##
## NEGATIVE CONTROLS: a changed input still runs again; the same tool copied
## OUT of the store, so that no declared root leads to its runtime, is not
## listed and is not reused; nor is a tool found through a passed-through
## `PATH`; nor is a declared tool on a glibc the project
## built itself; a library beside the runtime is never listed.

import std/[os, sequtils, strutils, unittest]

import repro_build_engine
import repro_core
import repro_core/[host_nix_calls, nix_store_roots, nix_wrapper_libc,
  toolchain_runtimes]
import repro_hash
import repro_local_store
import repro_test_support
import repro_test_support/[process_fixtures, reasoned_skip]

const
  ReuseDecisions = {cdHit, cdHybridCutoff}
  Enabled = defined(linux) and defined(amd64)
  SkipReason = "needs x86_64 Linux with nix-build and cc from the Nix store"
  NixpkgsGlibc =
    "/nix/store/km4g87jxsqxvcq344ncyb8h1i6f3cqxh-glibc-2.40-218"
    ## The glibc of nixpkgs 25.05, not the one this repository builds with.

const ToolSource = """
#include <stdio.h>
#include <math.h>
#include <string.h>
int main(int argc, char **argv) {
  /* tool <input> <output> <runs>: copies input to output, logs the run and
     the C runtime this process really has mapped. */
  char buf[4096]; size_t n;
  if (argc != 4) return 64;
  FILE *in = fopen(argv[1], "r"), *out = fopen(argv[2], "w");
  FILE *runs = fopen(argv[3], "a"), *maps;
  if (!in || !out || !runs) return 66;
  while ((n = fread(buf, 1, sizeof buf, in)) > 0) fwrite(buf, 1, n, out);
  fprintf(out, "%.0f\n", floor(sqrt((double)argc)));
  fclose(in); fclose(out);
  maps = fopen("/proc/self/maps", "r");
  while (maps && fgets(buf, sizeof buf, maps))
    if (strstr(buf, "libc.so.6")) { fputs(strchr(buf, '/'), runs); break; }
  fclose(runs);
  return 0;
}
"""

const FixtureExpression = """
{ bash, coreutils, cc, glibc, other, source }:
let
  build = name: script: derivation {
    inherit name;
    system = "x86_64-linux";
    builder = "${builtins.storePath bash}/bin/bash";
    args = [ "-euc" script ];
    PATH = "${builtins.storePath cc}/bin:${builtins.storePath coreutils}/bin";
  };
  libc = builtins.storePath glibc;
  runtime = builtins.storePath other;
  private = build "private-glibc" ''
    mkdir -p $out/lib
    for f in ld-linux-x86-64.so.2 libc.so.6 libm.so.6; do
      cp -L ${libc}/lib/$f $out/lib/$f
    done
    # Other bytes than the original, or a store that links equal files
    # together would give both one identity.
    chmod u+w $out/lib/libc.so.6
    echo >> $out/lib/libc.so.6
  '';
  borrowed = build "borrowed-glibc" ''
    mkdir -p $out/lib
    cp -L ${libc}/lib/ld-linux-x86-64.so.2 ${libc}/lib/libc.so.6 $out/lib/
    ln -s ${private}/lib/libm.so.6 $out/lib/libm.so.6
  '';
  toolOn = libc: build "tool-on-another-glibc" ''
    mkdir -p $out/bin
    cc ${builtins.toFile "tool.c" (builtins.readFile source)} -o $out/bin/tool \
      -Wl,--dynamic-linker=${libc}/lib/ld-linux-x86-64.so.2 \
      -Wl,-rpath,${libc}/lib -lm
  '';
  shell = build "shell-on-another-glibc" ''
    mkdir -p $out/bin
    echo '#include <unistd.h>
    int main(int argc, char **argv) {
      if (argc != 2) return 64;
      return execl("${builtins.storePath bash}/bin/bash", "bash", "-c",
                   argv[1], (char *)0);
    }' > s.c
    cc s.c -o $out/bin/shell \
      -Wl,--dynamic-linker=${runtime}/lib/ld-linux-x86-64.so.2 \
      -Wl,-rpath,${runtime}/lib
  '';
in {
  inherit private borrowed shell;
  tool = toolOn runtime;
  privateTool = toolOn private;
}
"""

type Fixture = object
  root, tool, shell, runtime, private, privateTool, borrowed: string

proc storeRootOfExe(name: string): string =
  let exe = findExe(name)
  if exe.len > 0: contentAddressedRoot(expandFilename(exe)) else: ""

let
  bashRoot = storeRootOfExe("bash")
  coreutilsRoot = storeRootOfExe("cp")
  ccRoot = storeRootOfExe("cc")
  glibcRoots = nixCompilerWrapperLibcs([ccRoot])
  enabled = Enabled and findExe("nix-build").len > 0 and
    bashRoot.startsWith("/nix/store/") and
    coreutilsRoot.startsWith("/nix/store/") and glibcRoots.len > 0

proc makeFixture(): Fixture =
  result.root = getTempDir() / ("toolchain-runtime-" & $getCurrentProcessId())
  releaseDirAtProcessExit(result.root)
  createDir(result.root)
  let fetched = runHostNixOrRaise(resolveNixStoreExe(""),
    @["--realise", NixpkgsGlibc], mergeStderr = false)
  if fetched.exitCode != 0:
    raise newException(OSError, "cannot fetch " & NixpkgsGlibc & ":\n" &
      fetched.errorOutput)
  result.runtime = NixpkgsGlibc
  writeFile(result.root / "tool.c", ToolSource)
  writeFile(result.root / "fixture.nix", FixtureExpression)
  proc built(root, attr: string): string =
    # Links not followed: `nix-build` is a link to the multi-call `nix`.
    let exe = findExe("nix-build", followSymlinks = false)
    let ran = runHostNixOrRaise(exe, @["--no-out-link",
      root / "fixture.nix", "-A", attr,
      "--argstr", "bash", bashRoot, "--argstr", "coreutils", coreutilsRoot,
      "--argstr", "cc", ccRoot, "--argstr", "glibc", glibcRoots[0],
      "--argstr", "other", NixpkgsGlibc,
      "--arg", "source", root / "tool.c"], mergeStderr = false)
    if ran.exitCode != 0:
      raise newException(OSError, "nix-build failed:\n" & ran.errorOutput)
    ran.output.strip()
  result.tool = built(result.root, "tool")
  result.shell = built(result.root, "shell")
  result.private = built(result.root, "private")
  result.privateTool = built(result.root, "privateTool")
  result.borrowed = built(result.root, "borrowed")

proc config(f: Fixture; name: string;
            hosting: MonitorHostingMode): BuildEngineConfig =
  let repoRoot = ReprobuildRepoRoot
  let tools = prepareMonitorTools(repoRoot, f.root, "toolchain-runtime")
  putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
  result = defaultBuildEngineConfig(f.root / name / "cache")
  result.bypassRunQuota = true
  result.fallbackToRunQuotaBypass = true
  result.maxParallelism = 1'u32
  result.monitorCliPath = tools.monitorCliPath
  result.monitorCliArgs = tools.monitorCliArgs
  result.monitorHosting = hosting

proc edge(f: Fixture; name: string; argv, env: seq[string];
          hosting: MonitorHostingMode): BuildAction =
  ## The hosted form cannot deny the network (the engine enters no
  ## namespace), and a result made without that is not stored; so its edges
  ## declare the escape hatch, and the wrapped ones stay enforced.
  let id = "toolchain-runtime/" & name
  result = action(id, argv, cwd = f.root / name, inputs = [],
    outputs = ["out.txt"], env = env, cacheable = true,
    weakFingerprint = weakFingerprintFromText(id),
    actionCachePolicy = ffpHybrid,
    dependencyPolicy = automaticMonitorGatheringPolicy(),
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  if hosting != mhmNever:
    result.networkEscapeHatch = "the monitor is hosted in the engine"

proc runs(f: Fixture; name: string): seq[string] =
  readFile(f.root / name / "runs.log").strip().splitLines()

proc build(edge: BuildAction; config: BuildEngineConfig): ActionResult =
  let run = runBuild(graph([edge]), config)
  result = run.results[0]
  checkpoint(edge.id & ": status=" & $result.status & " decision=" &
    $result.cacheDecision & " reason=" & result.reason & " stderr=" &
    result.stderr & " diagnostics=" & result.evidence.diagnostics.join("; "))
  for event in run.trace:
    checkpoint("  " & event.event & ": " & event.detail)
  check result.status in {asSucceeded, asCacheHit, asUpToDate}

proc prepare(f: Fixture; name: string) =
  createDir(f.root / name)
  writeFile(f.root / name / "in.txt", "one\n")

proc exerciseReuse(f: Fixture; name: string; argv, env: seq[string];
                   hosting: MonitorHostingMode) =
  f.prepare(name)
  let edge = f.edge(name, argv, env, hosting)
  let config = f.config(name, hosting)
  check build(edge, config).launched
  # The fixture's own premise: the process ran on the OTHER runtime.
  check f.runs(name) == @[f.runtime / "lib" / "libc.so.6"]

  let second = build(edge, config)
  check second.cacheDecision in ReuseDecisions
  check not second.launched
  check f.runs(name).len == 1

  writeFile(f.root / name / "in.txt", "another line\n")
  check build(edge, config).launched
  check f.runs(name).len == 2
  check readFile(f.root / name / "out.txt").startsWith("another line")

const ToolArgs = @["in.txt", "out.txt", "runs.log"]

proc exerciseImage(f: Fixture; name: string; hosting: MonitorHostingMode) =
  ## The tool is the action's own image.
  f.exerciseReuse(name, @[f.tool / "bin" / "tool"] & ToolArgs,
    @["PATH=" & f.tool / "bin"], hosting)

proc exercisePath(f: Fixture; name: string; hosting: MonitorHostingMode) =
  ## A shell finds the tool on the declared PATH. A declared shell, from the
  ## store: the host's `/bin/sh` runs on whatever runtime the host has.
  f.exerciseReuse(name,
    @[bashRoot / "bin" / "bash", "-c", "tool " & ToolArgs.join(" ")],
    @["PATH=" & f.tool / "bin"], hosting)

proc exerciseNotTrusted(f: Fixture; edge: BuildAction; name: string;
                        hosting: MonitorHostingMode; runtime = "") =
  let runtime = if runtime.len > 0: runtime else: f.runtime
  let config = f.config(name, hosting)
  let first = build(edge, config)
  check first.launched
  # Refused for THIS reason: an edge that is not stored for another one
  # would pass the checks below with every runtime trusted.
  check first.evidence.diagnostics.anyIt("C runtime" in it and
    runtime in it)
  let second = build(edge, config)
  check second.launched
  check second.cacheDecision notin ReuseDecisions
  check f.runs(name).len == 2

proc exerciseUndeclared(f: Fixture; name: string;
                        hosting: MonitorHostingMode) =
  ## The same tool outside the store: nothing the action declares leads to
  ## its runtime.
  f.prepare(name)
  let loose = f.root / name / "tool"
  copyFileWithPermissions(f.tool / "bin" / "tool", loose)
  f.exerciseNotTrusted(f.edge(name, @[loose] & ToolArgs,
    @["PATH=" & coreutilsRoot / "bin"], hosting), name, hosting)

proc exerciseUnkeyedPath(f: Fixture; name: string;
                         hosting: MonitorHostingMode) =
  ## `PATH` is declared AND passed through, so nothing is listed, not even
  ## the runtime of the action's own image.
  f.prepare(name)
  var edge = f.edge(name,
    @[f.shell / "bin" / "shell", "tool " & ToolArgs.join(" ")],
    @["PATH=" & f.tool / "bin"], hosting)
  edge.envPassthrough = @["PATH"]
  f.exerciseNotTrusted(edge, name, hosting)

proc exerciseOwnGlibc(f: Fixture; name: string;
                      hosting: MonitorHostingMode) =
  ## Declared and keyed like the reused tool; only its glibc differs, one the
  ## project built and nixpkgs' cache never signed.
  f.prepare(name)
  f.exerciseNotTrusted(f.edge(name,
    @[f.privateTool / "bin" / "tool"] & ToolArgs,
    @["PATH=" & f.privateTool / "bin"], hosting), name, hosting, f.private)

const NoListReason = "this io-mon has no list of trusted C runtimes"

suite "a declared toolchain that runs on its own glibc":
  test "wrapped: the tool as the action's own image is reused":
    if not enabled: skip(SkipReason)
    else: makeFixture().exerciseImage("wrapped-image", mhmNever)

  test "hosted: the tool as the action's own image is reused":
    if not enabled: skip(SkipReason)
    else: makeFixture().exerciseImage("hosted-image", mhmRequired)

  test "wrapped: the tool found on the declared PATH is reused":
    if not enabled: skip(SkipReason)
    else: makeFixture().exercisePath("wrapped-path", mhmNever)

  test "hosted: the tool found on the declared PATH is reused":
    if not enabled: skip(SkipReason)
    else: makeFixture().exercisePath("hosted-path", mhmRequired)

  test "wrapped: a runtime no declared root leads to is not trusted":
    if not enabled: skip(SkipReason)
    elif not MonitorTakesExemptImages: skip(NoListReason)
    else: makeFixture().exerciseUndeclared("wrapped-undeclared", mhmNever)

  test "hosted: a runtime no declared root leads to is not trusted":
    if not enabled: skip(SkipReason)
    elif not MonitorTakesExemptImages: skip(NoListReason)
    else: makeFixture().exerciseUndeclared("hosted-undeclared", mhmRequired)

  test "wrapped: a tool found through a PATH outside the key is not trusted":
    if not enabled: skip(SkipReason)
    elif not MonitorTakesExemptImages: skip(NoListReason)
    else: makeFixture().exerciseUnkeyedPath("wrapped-unkeyed", mhmNever)

  test "hosted: a tool found through a PATH outside the key is not trusted":
    if not enabled: skip(SkipReason)
    elif not MonitorTakesExemptImages: skip(NoListReason)
    else: makeFixture().exerciseUnkeyedPath("hosted-unkeyed", mhmRequired)

  test "wrapped: a glibc the project built itself is not trusted":
    if not enabled: skip(SkipReason)
    elif not MonitorTakesExemptImages: skip(NoListReason)
    else: makeFixture().exerciseOwnGlibc("wrapped-own", mhmNever)

  test "hosted: a glibc the project built itself is not trusted":
    if not enabled: skip(SkipReason)
    elif not MonitorTakesExemptImages: skip(NoListReason)
    else: makeFixture().exerciseOwnGlibc("hosted-own", mhmRequired)

  test "only the nixpkgs cache's signature counts":
    proc signed(signatures: string): bool =
      nixpkgsSignedEntries("""{"/nix/store/a": {"ultimate": false, """ &
        "\"signatures\": " & signatures & "}}") == @["/nix/store/a"]
    check signed("""["cache.nixos.org-1:AAAA"]""")
    check signed("""["cache.example.org-1:AAAA", "cache.nixos.org-1:BBBB"]""")
    check not signed("[]")
    check not signed("null")
    check not signed("""["cache.example.org-1:AAAA"]""")
    check not signed("""["cache.nixos.org-10:AAAA"]""")
    check not signed("""["cache.nixos.org-1"]""")
    check not signed("""["x:cache.nixos.org-1:AAAA"]""")
    check nixpkgsSignedEntries("").len == 0
    check nixpkgsSignedEntries("""{"/nix/store/a": null}""").len == 0
    check nixpkgsSignedEntries("""[{"path": "/nix/store/a"}]""").len == 0

  test "only roots the key names lead to a runtime":
    # Pure: store paths need not exist to be roots.
    const
      A = "/nix/store/00000000000000000000000000000000-a"
      B = "/nix/store/11111111111111111111111111111111-b"
    proc roots(env, passthrough: seq[string]): seq[string] =
      var edge = action("roots", [B / "bin" / "x"], env = env,
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      edge.envPassthrough = passthrough
      keyedToolchainRoots(edge)
    check roots(@["PATH=" & A / "bin"], @[]) == @[B, A]
    check roots(@["PATH=" & A / "bin"], @["PATH"]).len == 0
    check roots(@["PATH=" & A / "bin"], @["NODE_PATH"]).len == 0
    check roots(@[], @[]).len == 0
    check roots(@[], @["PATH"]).len == 0
    check roots(@["PATH="], @[]).len == 0
    check roots(@["PATH=" & A / "bin", "PATH=/bin"], @[]) == @[B]
    check roots(@["PATH=/bin", "PATH=" & A / "bin"], @["HOME"]) == @[B, A]

  test "a root the store does not know does not hide the others":
    if not enabled: skip(SkipReason)
    else:
      let f = makeFixture()
      let unknown = "/nix/store/" & repeat('0', 32) & "-unknown"
      check f.runtime / "lib" / "libc.so.6" in
        toolchainRuntimeFiles([unknown, f.tool])

  test "exactly the three runtime files of the closure are listed":
    if not enabled: skip(SkipReason)
    else:
      let f = makeFixture()
      let listed = toolchainRuntimeFiles([f.tool])
      check listed.filterIt(it.startsWith(f.runtime & "/")) ==
        GlibcRuntimeFileNames.mapIt(f.runtime / "lib" / it)
      for path in listed:
        check path.extractFilename in GlibcRuntimeFileNames
      check fileExists(f.runtime / "lib" / "libpthread.so.0")
      # Asked again, the answer is the same.
      check toolchainRuntimeFiles([f.tool]) == listed

  test "a glibc without the signature is found and not listed":
    if not enabled: skip(SkipReason)
    else:
      let f = makeFixture()
      check glibcRuntimeFiles(f.private).len == 3
      check not toolchainRuntimeFiles([f.privateTool]).anyIt(
        it.startsWith(f.private & "/"))

  test "a runtime that borrows a file from another entry is not one":
    if not enabled: skip(SkipReason)
    else:
      let f = makeFixture()
      check glibcRuntimeFiles(f.private).len == 3
      check glibcRuntimeFiles(f.borrowed).len == 0

  test "no store root, or a Nix that does not answer, lists nothing":
    if not enabled: skip(SkipReason)
    else:
      let f = makeFixture()
      check toolchainRuntimeFiles([f.root, "", "/bin"]).len == 0
      check toolchainRuntimeFiles([f.tool],
        nixStore = coreutilsRoot / "bin" / "false").len == 0
      check toolchainRuntimeFiles([f.tool],
        nixStore = f.root / "no-such-nix-store").len == 0
