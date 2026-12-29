## The C runtime of a declared toolchain is named to the monitor only when Nix
## verifies its store entry's signature against the public nixpkgs cache's key.
##
## No mocks: real store entries, real signatures, the host's own Nix. The
## signatures are made in a PRIVATE store (`nix --store <directory>`) with keys
## this test generates, so the host's store keeps the entries the test built
## but never a signature it made, and no privilege is needed. The runtime files
## themselves are looked at in `/nix/store`, where every entry used here exists
## too.
##
## NEGATIVE CONTROLS, each with its premise checked first: a glibc built here
## and signed under the cache's key NAME with another key; the same one signed
## by a key the host's configuration signs with, and by one it trusts to
## download from; a content-addressed one, which
## Nix verifies whatever its signature says. POSITIVE CONTROL: the glibc the
## public cache signed, in the same store and by the same calls.

import std/[os, sequtils, strutils, unittest]

from repro_build_engine import contentAddressedRoot
import repro_core/[host_nix_calls, nix_store_roots, toolchain_runtimes]
import repro_test_support/[process_fixtures, reasoned_skip]

const
  Enabled = defined(linux) and defined(amd64)
  SkipReason = "needs x86_64 Linux with nix-build and bash from the Nix store"
  NixpkgsGlibc =
    "/nix/store/km4g87jxsqxvcq344ncyb8h1i6f3cqxh-glibc-2.40-218"
    ## The glibc of nixpkgs 25.05, fetched from the public cache.

const PrivateGlibc = """
{ bash, coreutils, glibc }:
derivation {
  name = "private-glibc";
  system = "x86_64-linux";
  builder = "${builtins.storePath bash}/bin/bash";
  PATH = "${builtins.storePath coreutils}/bin";
  args = [ "-euc" ''
    mkdir -p $out/lib
    for f in ld-linux-x86-64.so.2 libc.so.6 libm.so.6; do
      cp -L ${builtins.storePath glibc}/lib/$f $out/lib/$f
    done
    chmod u+w $out/lib/libc.so.6
    echo >> $out/lib/libc.so.6
  '' ];
}
"""

proc storeRootOfExe(name: string): string =
  let exe = findExe(name)
  if exe.len > 0: contentAddressedRoot(expandFilename(exe)) else: ""

let
  bashRoot = storeRootOfExe("bash")
  coreutilsRoot = storeRootOfExe("cp")
  # Links not followed: `nix-build` is a link to the multi-call `nix`.
  nixBuild = findExe("nix-build", followSymlinks = false)
  nix = hostNixExecutable(followSymlinks = false)
  nixStore = resolveNixStoreExe("")
  enabled = Enabled and nixBuild.len > 0 and nix.len > 0 and
    nixStore.len > 0 and bashRoot.startsWith("/nix/store/") and
    coreutilsRoot.startsWith("/nix/store/")

proc run(exe: string; args: openArray[string]): string =
  ## stdout of a Nix command that must succeed.
  let ran = runHostNixOrRaise(exe, args, mergeStderr = false)
  if ran.exitCode != 0:
    raise newException(OSError, exe & " " & args.join(" ") & " failed:\n" &
      ran.errorOutput)
  ran.output.strip()

const NixCommand = ["--extra-experimental-features", "nix-command"]

type Fixture = object
  root: string
  privateGlibc: string  ## built here, on this host's store, never signed there
  addressed: string     ## the same files, added by their content

var fixture: Fixture
var storeCount = 0

proc theFixture(): Fixture =
  ## Made once, by the first case that needs it.
  if fixture.root.len == 0:
    let root = getTempDir() / ("runtime-signature-" & $getCurrentProcessId())
    releaseDirAtProcessExit(root)
    createDir(root)
    discard run(nixStore, ["--realise", NixpkgsGlibc])
    writeFile(root / "private.nix", PrivateGlibc)
    let built = run(nixBuild, ["--no-out-link", root / "private.nix",
      "--argstr", "bash", bashRoot, "--argstr", "coreutils", coreutilsRoot,
      "--argstr", "glibc", NixpkgsGlibc])
    let copy = root / "addressed-glibc"
    createDir(copy / "lib")
    for name in GlibcRuntimeFileNames:
      copyFileWithPermissions(built / "lib" / name, copy / "lib" / name)
    fixture = Fixture(root: root, privateGlibc: built,
      addressed: run(nixStore, ["--add", copy]))
  fixture

proc newKey(f: Fixture; name: string): string =
  ## A file holding a new secret key named `name`.
  result = f.root / (name & ".secret")
  if not fileExists(result):
    writeFile(result, run(nix, @NixCommand &
      @["key", "generate-secret", "--key-name", name]))

proc storeWith(f: Fixture; entries: openArray[string]): string =
  ## A new private store holding `entries` and their closures, with the
  ## signatures the host's store has for them. New each time, so that no
  ## answer remembered for another case is met.
  inc storeCount
  result = f.root / ("store-" & $storeCount)
  discard run(nix, @NixCommand &
    @["copy", "--offline", "--no-check-sigs", "--to", result] & @entries)
  # Entries are read-only; the fixture's directory must be removable.
  discard run(coreutilsRoot / "bin" / "chmod", ["-R", "u+w", result])

proc sign(store, keyFile, entry: string) =
  discard run(nix, @NixCommand &
    @["--store", store, "store", "sign", "--key-file", keyFile, entry])

proc pathInfo(store, entry: string): string =
  let base = @NixCommand & @["--store", store, "path-info", "--offline",
    "--json"]
  # A Nix older than `--json-format` prints that same format without it.
  let ran = runHostNixOrRaise(nix, base & @["--json-format", "1", entry],
    mergeStderr = false)
  if ran.exitCode == 0: ran.output.strip() else: run(nix, base & @[entry])

proc plainVerify(store, entry: string; hostKeys = false): int =
  ## What Nix says of `entry` with the host's own settings, but for the keys
  ## to trust: those are the cache's alone unless `hostKeys`.
  var keys: seq[string]
  if not hostKeys:
    keys = @["--option", "trusted-public-keys", NixpkgsCachePublicKey]
  runHostNixOrRaise(nix, @NixCommand & @["--store", store] & keys &
    @["store", "verify", "--offline", "--no-contents", "--sigs-needed", "1",
    entry]).exitCode

proc publicHalf(keyFile: string): string =
  let ran = runHostNixOrRaise(nix, @NixCommand &
    @["key", "convert-secret-to-public"], stdinData = readFile(keyFile),
    mergeStderr = false)
  if ran.exitCode != 0:
    raise newException(OSError, "nix key convert-secret-to-public failed:\n" &
      ran.errorOutput)
  ran.output.strip()

proc runtimeOf(entry: string): seq[string] =
  GlibcRuntimeFileNames.mapIt(expandFilename(entry / "lib" / it))

suite "the signature of a toolchain's C runtime":
  test "a glibc the public nixpkgs cache signed is listed":
    if not enabled: skip(SkipReason)
    else:
      let f = theFixture()
      let store = f.storeWith([NixpkgsGlibc])
      check toolchainRuntimeFiles([NixpkgsGlibc], store = store) ==
        runtimeOf(NixpkgsGlibc)
      # And in the host's own store, as the engine asks.
      check toolchainRuntimeFiles([NixpkgsGlibc]) == runtimeOf(NixpkgsGlibc)

  test "a signature under the cache's key name by another key does not count":
    if not enabled: skip(SkipReason)
    else:
      let f = theFixture()
      let store = f.storeWith([f.privateGlibc])
      store.sign(f.newKey(NixpkgsCacheKeyName), f.privateGlibc)
      # The premises: it is a glibc by its files, its signature names the key.
      check glibcRuntimeFiles(f.privateGlibc).len == 3
      check nixpkgsSignedEntries(store.pathInfo(f.privateGlibc)) ==
        @[f.privateGlibc]
      # Its closure holds the nixpkgs glibc its files name; that one is listed.
      check toolchainRuntimeFiles([f.privateGlibc], store = store) ==
        runtimeOf(NixpkgsGlibc)

  test "a signature by a key this host signs with does not count":
    if not enabled: skip(SkipReason)
    else:
      let f = theFixture()
      let store = f.storeWith([f.privateGlibc])
      let own = f.newKey("host-key-1")
      store.sign(f.newKey(NixpkgsCacheKeyName), f.privateGlibc)
      store.sign(own, f.privateGlibc)
      let before = getEnv("NIX_CONFIG")
      let had = existsEnv("NIX_CONFIG")
      putEnv("NIX_CONFIG", before & "\nsecret-key-files = " & own)
      defer:
        if had: putEnv("NIX_CONFIG", before) else: delEnv("NIX_CONFIG")
      # The premise: with that setting Nix itself accepts the entry.
      check store.plainVerify(f.privateGlibc) == 0
      check toolchainRuntimeFiles([f.privateGlibc], store = store) ==
        runtimeOf(NixpkgsGlibc)

  test "a signature by a key this host trusts does not count":
    # As on a host that downloads from a second cache.
    if not enabled: skip(SkipReason)
    else:
      let f = theFixture()
      let store = f.storeWith([f.privateGlibc])
      let trusted = f.newKey("other-cache-1")
      store.sign(f.newKey(NixpkgsCacheKeyName), f.privateGlibc)
      store.sign(trusted, f.privateGlibc)
      let before = getEnv("NIX_CONFIG")
      let had = existsEnv("NIX_CONFIG")
      putEnv("NIX_CONFIG", before & "\nextra-trusted-public-keys = " &
        publicHalf(trusted))
      defer:
        if had: putEnv("NIX_CONFIG", before) else: delEnv("NIX_CONFIG")
      # The premise: with the host's own list Nix accepts the entry.
      check store.plainVerify(f.privateGlibc, hostKeys = true) == 0
      check toolchainRuntimeFiles([f.privateGlibc], store = store) ==
        runtimeOf(NixpkgsGlibc)

  test "a content-addressed glibc is not listed":
    if not enabled: skip(SkipReason)
    else:
      let f = theFixture()
      let store = f.storeWith([f.addressed])
      store.sign(f.newKey(NixpkgsCacheKeyName), f.addressed)
      check glibcRuntimeFiles(f.addressed).len == 3
      # The premise: Nix accepts it, whoever signed it.
      check store.plainVerify(f.addressed) == 0
      check not toolchainRuntimeFiles([f.addressed], store = store).anyIt(
        it.startsWith(f.addressed & "/"))

  test "a stated content address is read in every shape":
    proc stated(fields: string): bool =
      nixpkgsSignedEntries("{\"/nix/store/a\": {" & fields &
        "\"signatures\": [\"cache.nixos.org-1:AAAA\"]}}") == @["/nix/store/a"]
    check stated("")
    check stated("\"ca\": null, ")
    check not stated("\"ca\": \"fixed:r:sha256:0\", ")
    check not stated("\"ca\": {\"method\": \"nar\"}, ")
    check not stated("\"ca\": \"\", ")

  test "an entry is verified once, however many roots lead to it":
    if not enabled: skip(SkipReason)
    else:
      let f = theFixture()
      # Two roots with the nixpkgs glibc in their closure, the second being it:
      # two entries, each with a signature to verify, one of them refused.
      let store = f.storeWith([f.privateGlibc, NixpkgsGlibc])
      store.sign(f.newKey(NixpkgsCacheKeyName), f.privateGlibc)
      let log = f.root / "calls.log"
      let counting = f.root / "counting-nix"
      writeFile(counting, "#!" & bashRoot & "/bin/bash\n" &
        "echo \"$*\" >> " & quoteShell(log) & "\n" &
        "exec " & quoteShell(nix) & " \"$@\"\n")
      setFilePermissions(counting, {fpUserRead, fpUserWrite, fpUserExec})
      let before = getEnv("REPRO_FOREIGN_ENV_NIX")
      let had = existsEnv("REPRO_FOREIGN_ENV_NIX")
      putEnv("REPRO_FOREIGN_ENV_NIX", counting)
      defer:
        if had: putEnv("REPRO_FOREIGN_ENV_NIX", before)
        else: delEnv("REPRO_FOREIGN_ENV_NIX")
      for step in 1 .. 5:
        check toolchainRuntimeFiles([f.privateGlibc, NixpkgsGlibc],
          nixStore = nixStore, store = store) == runtimeOf(NixpkgsGlibc)
      let calls = readFile(log).strip().splitLines()
      check calls.countIt(" store verify " in it) == 2
      check calls.countIt(" store verify " in it and
        it.endsWith(" " & f.privateGlibc)) == 1
      check calls.countIt(" store verify " in it and
        it.endsWith(" " & NixpkgsGlibc)) == 1
      check not calls.anyIt("--substituter" in it)

  test "when verifying is impossible nothing is listed":
    if not enabled: skip(SkipReason)
    else:
      let f = theFixture()
      let store = f.storeWith([NixpkgsGlibc])
      # A Nix that answers everything except `store verify`.
      let without = f.root / "nix-without-verify"
      writeFile(without, "#!" & bashRoot & "/bin/bash\n" &
        "case \" $* \" in *\" store verify \"*) exit 1;; esac\n" &
        "exec " & quoteShell(nix) & " \"$@\"\n")
      setFilePermissions(without, {fpUserRead, fpUserWrite, fpUserExec})
      let before = getEnv("REPRO_FOREIGN_ENV_NIX")
      let had = existsEnv("REPRO_FOREIGN_ENV_NIX")
      putEnv("REPRO_FOREIGN_ENV_NIX", without)
      defer:
        if had: putEnv("REPRO_FOREIGN_ENV_NIX", before)
        else: delEnv("REPRO_FOREIGN_ENV_NIX")
      check toolchainRuntimeFiles([NixpkgsGlibc], nixStore = nixStore,
        store = store).len == 0
