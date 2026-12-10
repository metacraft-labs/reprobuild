## ``piper`` — the local neural text-to-speech engine Agent Harbor's voice
## backends use.
##
## Local by design: the voice path must work without sending audio to a
## hosted service, so the engine is a packaged dependency rather than an API
## client.
##
## Two realizations, one per host family:
##
## * Linux (and macOS) through nixpkgs' ``piper-tts`` at the catalog's canonical
##   pin. Upstream's generic Linux archive is not offered: its executable and
##   the shared libraries beside it name the FHS dynamic loader, so they do not
##   start on NixOS, while the Nix arm runs on every host with a Nix store.
##   nixpkgs builds piper1-gpl, the maintained successor of rhasspy/piper, and
##   installs its ``piper`` entry point as ``bin/piper`` (1.3.0 at the pin;
##   unversioned here, like every canonical-pin attribute, so a pin bump does
##   not leave a stale number behind). The attribute is taken as nixpkgs
##   defines it, with its ``withTrain``/``withHTTP``/``withAlignment``
##   defaults; a narrower runtime-only closure would be an override expression
##   of its own, not a different selector.
## * Windows x86_64 through upstream's release zip. The archive carries a
##   ``piper/`` wrapper holding the executable plus the ONNX runtime DLLs and
##   espeak-ng data it loads relative to itself; stripComponents=1 flattens the
##   wrapper and keeps them adjacent. Its version is upstream's date-stamped
##   release tag, not a semver.

import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

const PiperVersion = "2023.11.14-2"

package piper:
  provisioning:
    nixPackage "nixpkgs#piper-tts", executablePath = "bin/piper",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

    # `version` is the program's: the release tag above names a date, and
    # this archive's `piper.exe --version` reports 1.2.0.
    tarball url = "https://github.com/rhasspy/piper/releases/download/" &
        PiperVersion & "/piper_windows_amd64.zip",
      sha256 = "f3c58906402b24f3a96d92145f58acba6d86c9b5db896d207f78dc80811efcea",
      archiveType = "zip",
      stripComponents = 1,
      executablePath = "piper.exe",
      version = "1.2.0",
      packageId = "piper@" & PiperVersion,
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:piper@" & PiperVersion &
        ":windows-x86_64:sha256:f3c58906402b24f3a96d92145f58acba6d86c9b5db896d207f78dc80811efcea"
