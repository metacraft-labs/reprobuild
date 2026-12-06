## M19 verification `t_configuration_roots_bind_by_content`
## (Edge-Derived-Identities.md §3.2, the amendment "configuration roots",
## approved by the operator on 2026-12-04).
##
## A Nix client reads its configuration: the system file (`$NIX_CONF_DIR`,
## `/etc/nix` by default), the user's files and `NIX_CONFIG`. The
## realisation edge declares each place it reads as a named configuration
## root (`nix-config`, `nix-user-config.<i>`) and `NIX_CONFIG` as a
## passthrough. A read beneath a root is keyed by the root's name, the
## relative path and the file's content, never by where the host keeps the
## directory. So two hosts whose Nix configuration is the same share a
## realisation's record, and two that differ in one byte do not.
##
## Two hosts are two invocations with their own tool stores and their own
## copies of the configuration, at different paths, sharing one action
## cache. For each of the three places Nix reads (the system directory, a
## user file, `NIX_CONFIG`):
##   * identical content: the second host is served the first's record
##     (`portable-resolved`), the operator's falsifier, positive half;
##   * one setting different, a setting that changes no build: the second
##     host is not served, and realises the tool itself (negative half).
## And a configuration root declared at two locations refuses the
## invocation, naming both.
##
## A DECLARED CREDENTIAL (item 11 of the amendment, operator decision of
## 2026-12-05): the user file `!include`s an `access-tokens.conf`, which each
## Nix user root declares a credential. It is bound by presence alone:
##   * two hosts whose token files differ only in the token share the
##     record (the falsifier of the decision: bound by content, they miss);
##   * a host without the file is not served the record of one with it;
##   * no file of the action cache holds the token, its published BLAKE3
##     digest or its local content hash.
##
## MOCK POLICY -- NO MOCKS. The edges run through the real provisioning
## engine, the graph helper's `internal nix-realise` under the real monitor,
## and the host's Nix daemon. The configuration copies are real Nix
## configuration directories that the real Nix client reads.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, sequtils, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/nix_eval
import repro_core/nix_realise
import repro_interface_artifacts
import repro_local_store
import repro_local_store/portable_fingerprint
import repro_hash
import repro_local_store/nix_store_resolver
import repro_test_support
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the edges run the host's Nix"
  NixConfigEnv = ["NIX_CONF_DIR", "NIX_USER_CONF_FILES", "NIX_CONFIG",
    "NIX_CONFIG_HOME", "XDG_CONFIG_HOME", "XDG_CONFIG_DIRS"]

proc findRepoRoot(): string =
  var dir = parentDir(currentSourcePath())
  while dir.len > 1:
    if fileExists(dir / "repro.nim") and dirExists(dir / StdlibNixRel):
      return dir
    dir = parentDir(dir)
  raise newException(IOError, "cannot locate the reprobuild repo root")

proc expressionText(marker: string): string =
  "let pkgs = import " & findRepoRoot() / StdlibNixRel / "nixpkgs.nix" &
    "; in pkgs.runCommand \"repro-t-configuration-roots\" { } ''\n" &
    "  mkdir -p $out/bin\n" &
    "  printf '#!/bin/sh\\necho " & marker & "\\n' > $out/bin/t\n" &
    "  chmod +x $out/bin/t\n''\n"

proc toolUse(expression: string): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "configurationRoots",
    packageSelector: "configurationRoots", executableName: "t",
    nixProvisioning: @[InterfaceNixProvisioning(
      packageName: "configurationRoots",
      selector: "repro-t-configuration-roots", executablePath: "bin/t",
      expressionFile: expression)])

proc resultOf(run: BuildRunResult; id: string): ActionResult =
  for item in run.results:
    if item.id == id:
      return item
  raise newException(AssertionDefect, "missing result " & id)

proc traced(run: BuildRunResult; id, event: string): bool =
  for item in run.trace:
    if item.actionId == id and item.event == event:
      return true

proc sandboxed(): NixRealiseSetting =
  NixRealiseSetting(systemSandbox: nsmTrue, clientSandbox: nsmTrue,
    daemonVersion: "measured")

proc copyConfDir(dest: string) =
  ## A copy of the host's system Nix configuration directory, with links
  ## followed, so that the copy's client reads what the host's reads. A
  ## file this user cannot read (a root-only `netrc`) is left out: the
  ## host's client cannot read it either.
  let source = block:
    let fromEnv = getEnv("NIX_CONF_DIR")
    if fromEnv.len > 0: fromEnv else: "/etc/nix"
  createDir(dest)
  for kind, path in walkDir(source):
    if kind in {pcFile, pcLinkToFile}:
      let bytes =
        try: readFile(path)
        except IOError: continue
      writeFile(dest / extractFilename(path), bytes)

type Host = object
  ## One host: its tool store, and the Nix configuration it runs with.
  store: string
  env: seq[(string, string)]
    ## The Nix configuration variables, each "" to unset it.

proc withHostEnv[T](host: Host; body: proc (): T): T =
  ## Run `body` with `host`'s Nix configuration variables, then restore the
  ## caller's: the edges read them when they are built, and the engine when
  ## it launches them.
  var saved: seq[(string, bool, string)]
  for name in NixConfigEnv:
    saved.add((name, existsEnv(name), getEnv(name)))
    delEnv(name)
  for (name, value) in host.env:
    if value.len > 0:
      putEnv(name, value)
  try:
    result = body()
  finally:
    for (name, present, value) in saved:
      if present: putEnv(name, value) else: delEnv(name)

proc build(host: Host; expression, shared: string):
    tuple[run: BuildRunResult; realiseId: string] =
  ## The tool's provisioning edges, built and run as `host`, with portable
  ## recording into and lookup from `shared`.
  withHostEnv(host, proc (): tuple[run: BuildRunResult; realiseId: string] =
    registerNixEvaluationProvisioners()
    let edges = nixToolProvisioningEdges(toolUse(expression), host.store,
      parentDir(expression), realiseSetting = some(sandboxed()))
    var config = provisioningEngineConfig(host.store)
    config.actionCacheRoot = shared
    config.portableRoots = @[
      LogicalRoot(label: "tool-store", path: host.store, kind: lrkTracked)]
    config.portableLookup = true
    let resolution = hostNixStoreResolution()
    config.portableNixStore = resolution.resolver
    config.portableNixStorePrefetch = resolution.prefetch
    config.suppressTrace = false
    let run = runBuild(graph(edges.actions), config)
    for event in run.trace:
      if event.actionId == edges.rootId:
        checkpoint $event
    (run: run, realiseId: edges.rootId))

proc servedAcross(first, second: Host; expression, shared: string): bool =
  ## Whether `second` is served the record `first` made.
  let made = build(first, expression, shared)
  let produced = made.run.resultOf(made.realiseId)
  require produced.status == asSucceeded
  checkpoint "first host: " & $produced.cacheDecision & " portable=" &
    $produced.portable & " " & produced.portableWeakHex
  # The record is the realisation's own, portable: else there is nothing
  # the second host could be served, and the negative half would be vacuous.
  require produced.portable
  require produced.portableWeakHex.len > 0
  let other = build(second, expression, shared)
  let consumed = other.run.resultOf(other.realiseId)
  require consumed.status in {asSucceeded, asCacheHit}
  checkpoint "second host: " & $consumed.cacheDecision & " " &
    consumed.portableWeakHex
  other.run.traced(other.realiseId, "portable-resolved")

# A Nix tool's realisation is the graph helper image's `internal
# nix-realise` process, run under the monitor the engine names; both sit
# beside the graph-built engine, which this process therefore names as the
# running one.
discard useGraphBuiltEngine()

suite "configuration roots bind Nix's configuration by content":
  var root, shared, expression: string
  setup:
    root = createTempDir("repro-t-configuration-roots-", "")
    shared = root / "shared"
    expression = root / "tool" / "default.nix"
    createDir(expression.parentDir)
    writeFile(expression, expressionText("configuration-roots"))
  teardown:
    removeDir(root)

  proc hostWith(name: string; extraSystem, user, nixConfig: string): Host =
    ## A host named `name` under `root`: its own store, its own copy of the
    ## system configuration (with `extraSystem` appended), its own user
    ## configuration file holding `user`, no other user file, and
    ## `nixConfig` as `NIX_CONFIG`.
    let dir = root / name
    copyConfDir(dir / "etc-nix")
    if extraSystem.len > 0:
      let conf = dir / "etc-nix" / "nix.conf"
      writeFile(conf, readFile(conf) & "\n" & extraSystem & "\n")
    createDir(dir / "config" / "nix")
    writeFile(dir / "config" / "nix" / "nix.conf", user & "\n")
    Host(store: dir / "store", env: @[
      ("NIX_CONF_DIR", dir / "etc-nix"),
      ("XDG_CONFIG_HOME", dir / "config"),
      # No other user file: a directory that holds none.
      ("XDG_CONFIG_DIRS", dir / "no-xdg"),
      ("NIX_CONFIG", nixConfig)])

  proc hostWithToken(name, token: string): Host =
    ## A host whose user file `!include`s an `access-tokens.conf` holding
    ## `token`, or none when `token` is "": Nix's `!include` of an absent
    ## file is no error.
    result = hostWith(name, "", "log-lines = 30\n!include access-tokens.conf",
      "")
    if token.len > 0:
      writeFile(root / name / "config" / "nix" / "access-tokens.conf",
        "access-tokens = example.invalid=" & token & "\n")

  template skipUnlessNix(body: untyped) =
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        body

  test "the system configuration: same content shares, one setting " &
      "apart does not":
    skipUnlessNix:
      let a = hostWith("a", "", "log-lines = 30", "")
      let same = hostWith("b", "", "log-lines = 30", "")
      check servedAcross(a, same, expression, shared)
      let apart = hostWith("c", "log-lines = 26", "log-lines = 30", "")
      check not servedAcross(a, apart, expression, root / "shared-2")

  test "a user configuration file: same content shares, one setting " &
      "apart does not":
    skipUnlessNix:
      let a = hostWith("a", "", "log-lines = 30", "")
      let same = hostWith("b", "", "log-lines = 30", "")
      check servedAcross(a, same, expression, shared)
      let apart = hostWith("c", "", "log-lines = 31", "")
      check not servedAcross(a, apart, expression, root / "shared-2")

  test "NIX_CONFIG: same value shares, one setting apart does not":
    skipUnlessNix:
      let a = hostWith("a", "", "log-lines = 30", "log-lines = 40")
      let same = hostWith("b", "", "log-lines = 30", "log-lines = 40")
      check servedAcross(a, same, expression, shared)
      let apart = hostWith("c", "", "log-lines = 30", "log-lines = 41")
      check not servedAcross(a, apart, expression, root / "shared-2")

  test "a declared credential: tokens apart share, a missing file does not":
    skipUnlessNix:
      let a = hostWithToken("a", "tokenOfHostA0123456789")
      let other = hostWithToken("b", "theOtherHostsToken_9876543210")
      check servedAcross(a, other, expression, shared)
      let without = hostWithToken("c", "")
      check not servedAcross(a, without, expression, root / "shared-2")

  test "no file of the action cache holds a credential or its digest":
    skipUnlessNix:
      const Token = "tokenNobodyMayKeep_0123456789"
      let a = hostWithToken("a", Token)
      let made = build(a, expression, shared)
      let produced = made.run.resultOf(made.realiseId)
      require produced.status == asSucceeded
      require produced.portable
      let tokenFile = root / "a" / "config" / "nix" / "access-tokens.conf"
      let published = fileContentHex(tokenFile)
      # The local content hash, computed from the bytes: hashing the FILE
      # here would memoize its hash in the content table the build set up
      # under `shared`, the very thing the scan looks for.
      let content = readFile(tokenFile)
      var payload = newSeq[byte](content.len)
      for i, ch in content:
        payload[i] = byte(ord(ch))
      let local = localHash(payload).value
      var localBytes = newString(8)
      for i in 0 ..< 8:
        localBytes[i] = char((local shr (8 * i)) and 0xff)
      var scanned = 0
      for path in walkDirRec(shared):
        let bytes =
          try: readFile(path)
          except IOError: continue
        inc scanned
        if Token in bytes or published in bytes or localBytes in bytes or
            $local in bytes or
            toHex(local).toLowerAscii() in bytes.toLowerAscii():
          checkpoint "holds the credential or its digest: " & path
          fail()
      checkpoint "scanned " & $scanned & " files"
      check scanned > 0

  test "the Nix user roots declare access-tokens.conf a credential":
    let roots = nixConfigurationRoots(root / "etc-nix",
      [root / "xdg" / "nix" / "nix.conf"])
    var userRoots = 0
    for r in roots:
      if r.label.startsWith("nix-user-config."):
        inc userRoots
        check r.credentials == @["access-tokens.conf"]
      else:
        check r.credentials.len == 0
    check userRoots == 1
    # Credentials two actions declare for one root are merged; one that
    # leaves its root refuses the invocation.
    let one = action("declares-one", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      configurationRoots = [LogicalRoot(label: "nix-config",
        path: root / "one", kind: lrkTracked, credentials: @["netrc"])])
    let two = action("declares-two", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      configurationRoots = [LogicalRoot(label: "nix-config",
        path: root / "one", kind: lrkTracked,
        credentials: @["access-tokens.conf", "netrc"])])
    let merged = configurationRootsOf([one, two])
    check merged.len == 1
    check merged[0].credentials == @["access-tokens.conf", "netrc"]
    # Only an action that declares a credential binds it by presence: the
    # invocation's roots are scoped to each action's own declaration.
    let bystander = action("reads-the-same-file", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    check credentialScopedRoots(bystander, merged)[0].credentials.len == 0
    check credentialScopedRoots(one, merged)[0].credentials == @["netrc"]
    check credentialScopedRoots(two, merged)[0].credentials ==
      @["access-tokens.conf", "netrc"]
    check withoutCredentials(merged)[0].credentials.len == 0
    # And the declaration is part of the action's key, local and published:
    # the same edge without it binds the file by content.
    let undeclared = action("declares-one", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      configurationRoots = [LogicalRoot(label: "nix-config",
        path: root / "one", kind: lrkTracked)])
    check one.weakFingerprint != undeclared.weakFingerprint
    check "credential=nix-config:netrc" in portableStaticFields(one, false)
    check portableStaticFields(undeclared, false).allIt(
      not it.startsWith("credential="))
    let climbing = action("declares-climbing", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      configurationRoots = [LogicalRoot(label: "nix-config",
        path: root / "one", kind: lrkTracked,
        credentials: @["../secrets"])])
    var refusal = ""
    try:
      discard configurationRootsOf([climbing])
    except ValueError as err:
      refusal = err.msg
    checkpoint refusal
    check "../secrets" in refusal and "declares-climbing" in refusal

  test "a configuration root declared at two locations refuses, naming both":
    let first = action("declares-a", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      configurationRoots = [LogicalRoot(label: "nix-config",
        path: root / "one", kind: lrkTracked)])
    let second = action("declares-b", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      configurationRoots = [LogicalRoot(label: "nix-config",
        path: root / "two", kind: lrkTracked)])
    var config = defaultBuildEngineConfig(root / "scratch", shared)
    config.portableRoots = @[
      LogicalRoot(label: "project", path: root, kind: lrkTracked)]
    var refusal = ""
    try:
      discard runBuild(graph(@[first, second]), config)
    except ValueError as err:
      refusal = err.msg
    checkpoint refusal
    check "nix-config" in refusal
    check (root / "one") in refusal and (root / "two") in refusal
    check "declares-a" in refusal and "declares-b" in refusal

  test "a configuration root may not take another root's name":
    let declaring = action("declares-project", @["/bin/true"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      configurationRoots = [LogicalRoot(label: "project",
        path: root / "elsewhere", kind: lrkTracked)])
    var config = defaultBuildEngineConfig(root / "scratch", shared)
    config.portableRoots = @[
      LogicalRoot(label: "project", path: root, kind: lrkTracked)]
    var refusal = ""
    try:
      discard runBuild(graph(@[declaring]), config)
    except ValueError as err:
      refusal = err.msg
    checkpoint refusal
    check "project" in refusal and "declares-project" in refusal

  test "the configuration files are the ones Nix reads":
    # Nix 2.34's parse (src/libutil/configuration.cc): an include line is
    # its keyword and one path, split at any whitespace; an absent
    # `!include` is absent; an included file that cannot be read is skipped,
    # as Nix skips it.
    let dir = root / "closure"
    createDir(dir)
    writeFile(dir / "nix.conf", "log-lines = 1\ninclude\tby-tab.conf\n" &
      "!include missing.conf\n!include unreadable.conf\n" &
      "include  spaced.conf # a comment\n")
    writeFile(dir / "by-tab.conf", "")
    writeFile(dir / "spaced.conf", "")
    writeFile(dir / "unreadable.conf", "")
    setFilePermissions(dir / "unreadable.conf", {})
    let unreadableIsUnreadable =
      try: (discard readFile(dir / "unreadable.conf"); false)
      except IOError: true
    let closure = nixConfigFileClosure([dir / "nix.conf"])
    check closure.present.len >= 3
    check (dir / "by-tab.conf") in closure.present
    check (dir / "spaced.conf") in closure.present
    check closure.absent == @[dir / "missing.conf"]
    if unreadableIsUnreadable:
      # Not when the test runs as root, which reads it anyway.
      check (dir / "unreadable.conf") notin closure.present

  test "a user file outside a `nix` directory gets no root":
    # A root names a configuration directory, nothing broader.
    let roots = nixConfigurationRoots(root / "etc-nix",
      [root / "home" / "nix.conf", root / "xdg" / "nix" / "nix.conf"])
    var labels: seq[string]
    for r in roots:
      labels.add(r.label & "=" & r.path)
    checkpoint $labels
    check labels == @["nix-config=" & root / "etc-nix",
      "nix-user-config.1=" & root / "xdg" / "nix"]

  test "the launch is closed only where a daemon builds":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        proc realiseWith(url: string): BuildAction =
          var setting = sandboxed()
          setting.storeUrl = url
          let edges = nixToolProvisioningEdges(toolUse(expression),
            root / "store", root, realiseSetting = some(setting))
          edges.actions[^1]
        for url in ["daemon", "unix:///nix/var/nix/daemon-socket/socket", ""]:
          checkpoint url
          let closed = realiseWith(url)
          check closed.isolateHostEnvironment
          check "NIX_CONFIG" in closed.envPassthrough
        # A client that builds itself keeps the build's environment, and the
        # engine keeps its record on this host.
        let inherited = realiseWith("local")
        check not inherited.isolateHostEnvironment
        check inherited.envPassthrough.len == 0
        check environmentPublicationRefusal(inherited, false).len > 0
