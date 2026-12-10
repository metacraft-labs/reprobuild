## `armMatchesTarget` decides which of a package's tarball arms the per-arm
## conformance check realizes on a host. Catalog arms are written by hand, in
## the spellings authors use, so the match must read all of them:
##
##   * an empty field and `any` are both wildcards;
##   * `amd64` and `x64` are x86_64, and `arm64` is aarch64;
##   * tokens compare case-insensitively.
##
## A spelling the match does not read silently drops that arm from the check,
## which is the failure this guards against: an arm nobody realizes can stay
## wrong indefinitely.

import std/unittest

import repro_interface_artifacts
import repro_tool_profiles/tarball_conformance

proc arm(os, cpu: string): InterfaceTarballProvisioning =
  InterfaceTarballProvisioning(os: os, cpu: cpu,
    url: "https://example.invalid/tool.tar.gz", executablePath: "bin/tool")

suite "tarball arm matching":

  test "an empty field and any are both wildcards":
    # Mutation: `any` not read as a wildcard for the OS.
    check armMatchesTarget(arm("", ""), "linux", "x86_64")
    check armMatchesTarget(arm("any", "any"), "macos", "aarch64")
    check armMatchesTarget(arm("any", "x86_64"), "windows", "x86_64")
    check not armMatchesTarget(arm("any", "aarch64"), "windows", "x86_64")

  test "the x86_64 and aarch64 spellings catalogs use all match":
    # Mutations: not reading `amd64` / `x64` as x86_64, or `arm64` as
    # aarch64.
    check armMatchesTarget(arm("linux", "amd64"), "linux", "x86_64")
    check armMatchesTarget(arm("windows", "x64"), "windows", "x86_64")
    check armMatchesTarget(arm("macos", "arm64"), "macos", "aarch64")
    check not armMatchesTarget(arm("macos", "arm64"), "macos", "x86_64")
    check not armMatchesTarget(arm("linux", "amd64"), "linux", "aarch64")

  test "tokens compare case-insensitively, and a different OS never matches":
    # Mutation: comparing the arm's OS as written.
    check armMatchesTarget(arm("Linux", "X86_64"), "linux", "x86_64")
    check armMatchesTarget(arm("MacOS", "ARM64"), "macos", "aarch64")
    check not armMatchesTarget(arm("linux", ""), "windows", "x86_64")

