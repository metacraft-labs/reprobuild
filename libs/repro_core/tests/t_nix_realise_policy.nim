## The `nix-realise` edge's policy: what the store's sandbox setting, and
## whether impure derivations are enabled, make of a realisation's record
## (Edge-Derived-Identities.md §5.2 "`nix-realise` is keyed by declared,
## content-addressed facts", and the amendment "`nix-realise` as built").
##
## MOCK POLICY -- NO MOCKS. The policy cases build settings directly (they
## are plain values). The probe cases ask this host's real Nix, steering it
## only through the configuration variables Nix itself documents
## (https://nix.dev/manual/nix/latest/command-ref/conf-file.html): a system
## configuration directory of the test's own, and `NIX_CONFIG`.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_core/nix_realise
import repro_test_support/reasoned_skip

const NoNixReason = "[host N/A] no nix on PATH; the probe asks this " &
  "host's Nix"

proc setting(system, client: NixSandboxMode; impure = false;
             daemon = "2.34.8"): NixRealiseSetting =
  NixRealiseSetting(systemSandbox: system, clientSandbox: client,
    impureDerivations: impure, daemonVersion: daemon)

suite "the sandbox setting a store reports":

  test "each spelling Nix prints is read, and anything else is unknown":
    check parseNixSandboxMode("true\n") == nsmTrue
    check parseNixSandboxMode(" false ") == nsmFalse
    check parseNixSandboxMode("relaxed") == nsmRelaxed
    for text in ["", "yes", "1", "True", "true false"]:
      checkpoint text
      check parseNixSandboxMode(text) == nsmUnknown

  test "impure derivations are enabled only by that feature's own name":
    check hasImpureDerivations("fetch-tree flakes impure-derivations\n")
    check hasImpureDerivations("impure-derivations")
    check not hasImpureDerivations("fetch-tree flakes nix-command\n")
    check not hasImpureDerivations("not-impure-derivations")
    check not hasImpureDerivations("")

suite "what the setting makes of a realisation's record":

  test "sandboxed on both sides: cacheable and publishable":
    let policy = nixRealisePolicy(setting(nsmTrue, nsmTrue))
    check policy.cacheable
    check not policy.hostBound
    check policy.reason == ""

  test "sandbox = false on either side: kept on this host, never published":
    for (system, client) in [(nsmFalse, nsmTrue), (nsmTrue, nsmFalse),
                             (nsmFalse, nsmFalse)]:
      checkpoint $system & "/" & $client
      let policy = nixRealisePolicy(setting(system, client))
      check policy.cacheable
      check policy.hostBound
      check "sandbox = false" in policy.reason

  test "relaxed, impure derivations, or an unreadable setting: no record":
    # `relaxed` lets a `__noChroot` derivation build unsandboxed, and an
    # enabled `impure-derivations` lets an `__impure` one build at all;
    # neither is visible in the `drvPath`. An unreadable setting may be
    # either.
    for s in [setting(nsmRelaxed, nsmTrue), setting(nsmTrue, nsmRelaxed),
              setting(nsmTrue, nsmTrue, impure = true),
              setting(nsmFalse, nsmTrue, impure = true),
              setting(nsmUnknown, nsmTrue), setting(nsmTrue, nsmUnknown),
              setting(nsmTrue, nsmTrue, daemon = "")]:
      checkpoint $s
      let policy = nixRealisePolicy(s)
      check not policy.cacheable
      check policy.hostBound
      check policy.reason.len > 0

  test "the key text names every fact the policy read, and only those":
    let base = nixRealiseKeyText(setting(nsmTrue, nsmTrue))
    check base == nixRealiseKeyText(setting(nsmTrue, nsmTrue))
    for other in [setting(nsmFalse, nsmTrue), setting(nsmTrue, nsmFalse),
                  setting(nsmTrue, nsmTrue, impure = true),
                  setting(nsmTrue, nsmTrue, daemon = "2.34.9")]:
      checkpoint $other
      check nixRealiseKeyText(other) != base
    # The detail is a diagnostic, not a fact the realisation depends on.
    var detailed = setting(nsmTrue, nsmTrue)
    detailed.detail = "anything"
    check nixRealiseKeyText(detailed) == base

suite "this host's setting, read from Nix":

  test "the system configuration and this process's are read apart":
    if findExe("nix").len == 0:
      skip(NoNixReason)
    else:
      let confDir = createTempDir("repro-nix-realise-conf-", "")
      defer: removeDir(confDir)
      writeFile(confDir / "nix.conf", "sandbox = false\n")
      let savedConfig = getEnv("NIX_CONFIG")
      let hadConfig = existsEnv("NIX_CONFIG")
      defer:
        if hadConfig: putEnv("NIX_CONFIG", savedConfig)
        else: delEnv("NIX_CONFIG")
      # The system file says false; this process's own configuration says
      # relaxed. Each side reads only its own.
      putEnv("NIX_CONFIG", "sandbox = relaxed")
      let got = probeNixRealiseSetting(systemConfDir = confDir)
      checkpoint got.detail
      check got.systemSandbox == nsmFalse
      check got.clientSandbox == nsmRelaxed
      check got.daemonVersion.len > 0
      putEnv("NIX_CONFIG", "sandbox = true")
      let both = probeNixRealiseSetting(systemConfDir = confDir)
      check both.systemSandbox == nsmFalse
      check both.clientSandbox == nsmTrue
      check nixRealisePolicy(both).hostBound

  test "this host's default answer is what nix config show prints":
    if findExe("nix").len == 0:
      skip(NoNixReason)
    else:
      let got = probeNixRealiseSetting()
      checkpoint got.detail
      # The oracle: Nix's own answer, asked here without the module.
      let (shown, code) = execCmdEx("nix --extra-experimental-features " &
        "nix-command config show sandbox")
      require code == 0
      check got.clientSandbox == parseNixSandboxMode(shown)
      check got.clientSandbox != nsmUnknown
      check got.systemSandbox != nsmUnknown
      check got.daemonVersion.len > 0
      # The memoised host answer is the same reading.
      check hostNixRealiseSetting() == got

  test "a Nix that cannot answer leaves the setting unknown, saying why":
    let got = probeNixRealiseSetting(nix = "/nonexistent/bin/nix")
    check got.systemSandbox == nsmUnknown
    check got.clientSandbox == nsmUnknown
    check got.detail.len > 0
    check not nixRealisePolicy(got).cacheable
