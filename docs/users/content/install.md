---
title: Install reprobuild
description: Install repro on Linux, macOS or Windows through your package manager, Nix, Scoop or a release archive, and check that it runs.
kind: how-to
persona: developer
order: 5
platforms: [linux, macos, windows]
verifies:
  commands: [version]
  tests:
    - tests/integration/t_repro_version_verb.nim
unverified:
  - claim: "Each installation path on this page installs a working repro."
    reason: "No install scenario runs these commands in clean containers yet (the OpenTofu-style install test proposed for this page)."
    owner: unassigned
  - claim: "Release archives from v0.1.4 onward carry SHA256SUMS; no release-signing key is published yet."
    reason: "Taken from the README; a check against the releases API is needed so the statement moves with the releases."
    owner: unassigned
  - claim: "On macOS and on Linux without apt or dnf, the piped installer stops because its release verifier is not bundled."
    reason: "Read from the installer's detect_method and locate_verifier; no test runs the piped installer on those platforms."
    owner: unassigned
  - claim: "The Fedora and Alpine package lists for the release archive's C compiler precondition."
    reason: "Only the Debian list was run (a stock debian:12 container, 2026-11-11); the Fedora and Alpine lists are read from the deb/rpm dependency declarations and the distributions' package names."
    owner: unassigned
---

# Install reprobuild

This page shows each way to install `repro` and how to check that the result
runs. Pick the row for your system, follow its section, then go to
[Check that it worked](#check-that-it-worked).

| Your system | Install with | Updates come from |
|---|---|---|
| Debian, Ubuntu | [The installer](#debian-ubuntu-fedora-and-rhel-the-installer) (registers the apt repository) | `apt upgrade` |
| Fedora, RHEL, CentOS | [The installer](#debian-ubuntu-fedora-and-rhel-the-installer) (registers the dnf repository) | `dnf upgrade` |
| NixOS | [Nix and NixOS](#nix-and-nixos) (a configuration change) | your system configuration |
| Any system with Nix, including macOS | [Nix and NixOS](#nix-and-nixos) (`--method nix`) | your Nix profile |
| Windows | [The Windows installer](#windows-the-installer) (registers the Scoop bucket) | `scoop update reprobuild` |
| Anything else | [A release archive](#a-release-archive) | a new archive |

## Debian, Ubuntu, Fedora and RHEL: the installer

The installer detects your package manager, registers the Metacraft Labs
package repository and its signing key, and lets the package manager install
`reprobuild`. It needs root for the registration step.

### 1. Read the script

Read the script before you run it:

```bash
curl -fsSL https://get.reprobuild.com/sh | less
```

### 2. Run it

```bash
curl -fsSL https://get.reprobuild.com/sh | sh
```

To see the commands it would run without changing anything, add `--dry-run`:

```bash
curl -fsSL https://get.reprobuild.com/sh | sh -s -- --dry-run
```

:::note
The installer checks the downloaded keyring against a SHA-256 digest written
into the script, and the package manager checks every package against that key
from then on. The script itself arrives over HTTPS, so its own integrity rests
on the host that serves it.
:::

:::important
On macOS, and on a Linux distribution without apt or dnf, the installer falls
back to its tarball method. That method refuses to run without its release
verifier, which a piped installer does not have. Use
[Nix](#nix-and-nixos) or [a release archive](#a-release-archive) there.
:::

The installer's options:

<!-- generated:begin installer-help sh -->
```text
Usage: repro-install.sh [OPTIONS]

  --method auto|apt|dnf|pacman|tarball|nix|nixos|scoop
                        Install method. "auto" detects the native package
                        manager and falls back to "tarball" when there is
                        no repository for this platform. On NixOS it is
                        "nixos": print the configuration change that adds
                        reprobuild from the metacraft-labs/nixpkgs fork,
                        and install nothing. "nix" installs into your Nix
                        profile from that fork (nix profile install).
  --version VERSION     Install this exact version instead of the newest.
  --uninstall           Remove the package, the repository registration
                        and the trust anchor, then assert they are gone.
  --prefix PATH         Tarball-install prefix (default /usr/local).
  --no-completion       Tarball install: do not set up shell completion
                        for repro. (Native and Nix packages install their
                        completion files themselves.)
  --dry-run             Print the commands that would run; change nothing.
  --yes                 Do not prompt.
  -h, --help            This text.

Environment (see the comment block at the top of this file):
  REPRO_BASE_URL        Point every fetch at one base URL. This is the
                        single knob that retargets the installer at a
                        local or mirrored host.
  REPRO_REPO_DOMAIN     Repository domain (default metacraft-labs.com),
                        used only when REPRO_BASE_URL is unset.
  REPRO_DEB_URL REPRO_RPM_URL REPRO_ARCH_URL REPRO_DOWNLOADS_URL
  REPRO_KEYS_URL        Per-ecosystem overrides.
  REPRO_KEYRING_SHA256  Expected SHA-256 of the trust anchor (pinned to
                        the organisation key; empty fails closed).
  REPRO_ALLOW_UNPINNED_KEYRING=1
                        Proceed with an unpinned keyring. For tests only.
  REPRO_VERIFY_SCRIPT   Path to repro-verify-release.sh (tarball method).
  REPRO_ALLOW_TEST_KEY=1
                        Pass --allow-test-key to the verifier.
  REPRO_NO_COMPLETION=1 The same as --no-completion.
  REPRO_NIX_BRANCH      Branch of the nixpkgs fork to use (nix, nixos), by
                        its full name (nixos-26.05-metacraft); default:
                        the one matching this system's channel.
```
<!-- generated:end -->

Shell completion for `repro` works in Bash, Zsh and Fish without further
setup. The apt, dnf and pacman packages and the Nix package install the
completion scripts where each shell looks for them:
`share/bash-completion/completions/repro`, `share/fish/vendor_completions.d/repro.fish`
and, for Zsh, `share/zsh/vendor-completions/_repro` on Debian and Ubuntu and
`share/zsh/site-functions/_repro` elsewhere, under `/usr` or the Nix
package. Bash needs the distribution's `bash-completion` package, and Zsh needs
`compinit` to run in your `.zshrc`, as most Zsh setups already do. The
tarball method has no package to install them, so the installer runs
`repro hooks ensure --shell-autocomplete` for you: under `sudo` for the user
who ran `sudo`, in that user's home directory, and as `root` with no other
user for every user of the machine, under `/usr/local/share` (for Fish,
`/etc/fish/completions`, which Fish always reads). `--uninstall`
removes them again. To skip this, pass `--no-completion` or set
`REPRO_NO_COMPLETION=1`. On macOS, and on systems whose `passwd` or `group`
lookups (`/etc/nsswitch.conf`) name anything other than `files` or `systemd`,
group-writable folders are refused; `chmod g-w <folder>` makes such a folder
writable by its owner alone.

## Windows: the installer

The Windows installer registers the Metacraft Labs Scoop bucket and lets Scoop
install `reprobuild`. Scoop checks each download against the hash in the
bucket's manifest, on install and on every update.

### 1. Install Scoop

Install [Scoop](https://scoop.sh) if you do not have it.

### 2. Run the installer

In PowerShell, read the script, then run it:

```powershell
irm https://get.reprobuild.com/pwsh
irm https://get.reprobuild.com/pwsh | iex
```

Completion for `repro` in PowerShell is set up for you. Scoop's install
runs `repro hooks ensure --shell-autocomplete --profile`, which writes the
completion script and a short block in the `CurrentUserAllHosts` profile of
each PowerShell it finds (Windows PowerShell 5.1 and PowerShell 7 each have
one), and `scoop uninstall reprobuild` removes them again. With
`-Method tarball` the installer runs the same command itself, and
`-Uninstall` removes it. To skip this, pass `-NoCompletion` or set
`REPRO_NO_COMPLETION=1`. A profile loads only where the execution policy
allows scripts (`Get-ExecutionPolicy`; `RemoteSigned` does).

The installer's options:

<!-- generated:begin installer-help pwsh -->
```text
Usage: .\repro-install.ps1 [PARAMETERS]

  -Method <auto|scoop|tarball>   Install method (default: auto; registers Scoop bucket when Scoop is present).
  -Version <VERSION>             Install this exact version instead of the newest.
  -Uninstall                     Remove the package and clean up the shared bucket if unused.
  -BaseUrl <URL>                 Point every fetch at one base URL (default: $env:REPRO_BASE_URL).
  -Domain <DOMAIN>               Repository domain when -BaseUrl is unset (default: metacraft-labs.com).
  -BucketUrl <URL>               Override the Scoop bucket Git URL (default: $env:REPRO_BUCKET_URL).
  -Prefix <PATH>                 Destination directory for -Method tarball.
  -NoCompletion                  Do not set up shell completion (also REPRO_NO_COMPLETION=1).
  -DryRun                        Print the actions that would run; change nothing.
  -Yes                           Accepted for scripting compatibility (the installer never prompts).
```
<!-- generated:end -->

## Nix and NixOS

reprobuild is packaged in the Metacraft Labs fork of nixpkgs.

### NixOS

Run the installer. On NixOS it installs nothing and prints the change to make
to your system configuration:

```bash
curl -fsSL https://get.reprobuild.com/sh | sh
```

### Nix on any other system, including macOS

Install into your Nix profile:

```bash
curl -fsSL https://get.reprobuild.com/sh | sh -s -- --method nix
```

## A release archive

Each [release](https://github.com/metacraft-labs/reprobuild/releases) carries an
archive per platform and a `SHA256SUMS` file.

### 1. Download the archive and the checksum file

Set the version and your platform, then download both files:

```bash
VERSION={{ repro.version }}
PLATFORM=linux-x86_64
BASE=https://github.com/metacraft-labs/reprobuild/releases/download/v${VERSION}
curl -fsSLO "${BASE}/reprobuild-${VERSION}-${PLATFORM}.tar.gz"
curl -fsSLO "${BASE}/SHA256SUMS"
```

:::tabs
@tab Linux
Use `PLATFORM=linux-x86_64`, or `PLATFORM=linux-aarch64` on 64-bit Arm.
Releases after v0.2.35 carry the `linux-aarch64` archive; v0.2.35 and
earlier do not.

@tab macOS
Use `PLATFORM=darwin-aarch64`.

@tab Windows
Download `reprobuild-{{ repro.version }}-windows-x86_64.zip` from the release page.
:::

### 2. Check the archive against the checksum file

:::tabs
@tab Linux
```bash
sha256sum --ignore-missing -c SHA256SUMS
```

@tab macOS
```bash
shasum -a 256 --ignore-missing -c SHA256SUMS
```

@tab Windows
```powershell
Get-FileHash .\reprobuild-{{ repro.version }}-windows-x86_64.zip -Algorithm SHA256
```

Compare the printed hash with the archive's line in `SHA256SUMS`.
:::

### 3. Unpack it and put its bin directory on your PATH

```bash
tar -xzf "reprobuild-${VERSION}-${PLATFORM}.tar.gz"
export PATH="${PWD}/reprobuild-${VERSION}-${PLATFORM}/bin:${PATH}"
```

:::important
Keep `bin/` and `lib/` together. `repro` loads its libraries from a path
relative to its own location, so a `repro` copied out of the unpacked directory
on its own does not start.
:::

:::important
`repro` compiles each project file with a C compiler. On Linux without
Nix it uses the system C compiler at `/usr/bin/cc`, `/usr/bin/gcc` or
`/usr/bin/clang`, and does not install one of its own. The archive does not
carry one either, so install the compiler and the C library headers first,
together with `curl`, which fetches the Nim sources `repro` builds on first
use:

- Debian, Ubuntu: `apt-get install gcc libc6-dev curl xz-utils`
- Fedora: `dnf install gcc glibc-devel curl xz`
- Alpine: `apk add build-base curl xz`

Or name a compiler with `REPRO_BOOTSTRAP_CC=/absolute/path/to/cc`. The apt
and dnf packages declare the compiler as a dependency, so the installer
brings it in for you.
:::

:::danger
A checksum detects a corrupted download. It does not prove who built the
archive: the checksum file comes from the same place as the archive, and no
release-signing key is published yet.
:::

## Check that it worked

Run:

```bash
repro version
```

It prints the version of the `repro` on your `PATH`. `repro version --json`
prints the same information as JSON, with the protocol versions this binary
speaks. Neither needs a project or a running daemon.

<!-- generated:begin capture install version -->
<!-- generated:end -->

## Uninstall

- Installer: run it with `--uninstall`, shown below. It removes the package, the repository registration and the signing key, then checks that they are gone.
- Windows: `scoop uninstall reprobuild`.
- Nix: remove `reprobuild` from your profile or your system configuration.
- Release archive: delete the unpacked directory and remove it from `PATH`.

To uninstall with the installer:

```bash
curl -fsSL https://get.reprobuild.com/sh | sh -s -- --uninstall
```

## Related

- [Build your first project](tutorials/first-build.md)
- [Diagnose your setup with `repro health`](guides/troubleshooting/diagnose-with-repro-health.md)
