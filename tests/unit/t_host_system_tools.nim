import std/[sequtils, unittest]

import repro_project_dsl
import repro_interface_artifacts
import repro_dsl_stdlib/packages/system_tools
import repro_dsl_stdlib/packages/host_system_tools
import repro_dsl_stdlib/nixpkgs_pin

package hostCoreutilsConsumer:
  uses:
    "cut"
    "uname"
    "env"
    "timeout"
    "date"

package hostUtilLinuxConsumer:
  uses:
    "unshare"
    "nsenter"
    "setpriv"
    "flock"

const utilLinuxTools = ["unshare", "nsenter", "setpriv", "flock"]
  ## Tests that create user, mount or pid namespaces, or lock files from a
  ## shell, need these four. Under `repro test` an action's PATH holds only
  ## the tools its recipe declares, and with no package for them a recipe
  ## could not declare them at all ("does not declare provisioning:
  ## nixPackage metadata"), so such tests could not run there.

proc findPackage(name: string): PackageDef =
  for pkg in registeredPackages():
    if pkg.packageName == name:
      return pkg
  raise newException(ValueError, "package not registered: " & name)

suite "host system tool provisioning":
  for command in ["cut", "uname"]:
    test command & " selects the pinned host Coreutils executable":
      let pkg = findPackage(command)
      require pkg.nixProvisioning.len == 1
      check pkg.nixProvisioning[0].selector == "nixpkgs#coreutils"
      check pkg.nixProvisioning[0].executablePath == "bin/" & command
      check pkg.nixProvisioning[0].nixpkgsRev == CanonicalNixpkgsRev
      check pkg.nixProvisioning[0].nixpkgsNarHash == CanonicalNixpkgsNarHash

  test "host Coreutils channels reach consumer tool identities":
    let iface = toProjectInterface(findPackage("hostCoreutilsConsumer"),
      registeredPackages())
    require iface.toolUses.len == 5
    for command in ["cut", "uname", "env", "timeout", "date"]:
      let uses = iface.toolUses.filterIt(it.executableName == command)
      require uses.len == 1
      require uses[0].nixProvisioning.len == 1
      let provider = uses[0].nixProvisioning[0]
      check provider.selector == "nixpkgs#coreutils"
      check provider.executablePath == "bin/" & command
      check provider.nixpkgsRev == CanonicalNixpkgsRev
      check provider.nixpkgsNarHash == CanonicalNixpkgsNarHash

  test "namespace and file-lock tools select the pinned util-linux executables":
    for tool in utilLinuxTools:
      checkpoint tool
      let pkg = findPackage(tool)
      require pkg.nixProvisioning.len == 1
      # The `bin` output: util-linux has several, and the commands are there.
      check pkg.nixProvisioning[0].selector == "nixpkgs#util-linux.bin"
      check pkg.nixProvisioning[0].executablePath == "bin/" & tool
      check pkg.nixProvisioning[0].nixpkgsRev == CanonicalNixpkgsRev
      check pkg.nixProvisioning[0].nixpkgsNarHash == CanonicalNixpkgsNarHash
      # Linux tools: no macOS or Windows realization is declared.
      check pkg.tarballProvisioning.len == 0
      check pkg.scoopProvisioning.len == 0

  test "util-linux channels reach consumer tool identities":
    let iface = toProjectInterface(findPackage("hostUtilLinuxConsumer"),
      registeredPackages())
    require iface.toolUses.len == utilLinuxTools.len
    for tool in utilLinuxTools:
      checkpoint tool
      let uses = iface.toolUses.filterIt(it.executableName == tool)
      require uses.len == 1
      require uses[0].nixProvisioning.len == 1
      let provider = uses[0].nixProvisioning[0]
      check provider.selector == "nixpkgs#util-linux.bin"
      check provider.executablePath == "bin/" & tool
      check provider.nixpkgsRev == CanonicalNixpkgsRev
      check provider.nixpkgsNarHash == CanonicalNixpkgsNarHash

  test "SSH commands select the pinned host OpenSSH executables":
    for tool in ["ssh", "ssh-keygen"]:
      let pkg = findPackage(tool)
      check pkg.nixProvisioning.len == 1
      check pkg.nixProvisioning[0].selector == "nixpkgs#openssh"
      check pkg.nixProvisioning[0].executablePath == "bin/" & tool
      check pkg.nixProvisioning[0].nixpkgsRev == CanonicalNixpkgsRev
      check pkg.nixProvisioning[0].nixpkgsNarHash == CanonicalNixpkgsNarHash

  test "find uses the pinned Nix findutils provider":
    let pkg = findPackage("find")
    check pkg.nixProvisioning.len == 1
    check pkg.nixProvisioning[0].selector == "nixpkgs#findutils"
    check pkg.nixProvisioning[0].executablePath == "bin/find"

  test "configure comparison tools use the pinned Nix diffutils provider":
    for tool in ["cmp", "diff"]:
      let pkg = findPackage(tool)
      check pkg.nixProvisioning.len == 1
      check pkg.nixProvisioning[0].selector == "nixpkgs#diffutils"
      check pkg.nixProvisioning[0].executablePath == "bin/" & tool

  test "staging helpers use the pinned Nix coreutils provider":
    # `env`, `timeout` and `date` too: reprobuild's own recipe lists them for
    # its POSIX release-smoke edges, and with no package declaring them a
    # `--tool-provisioning=nix` build refused before planning ("env ... does
    # not declare provisioning: nixPackage metadata"), on every POSIX host.
    for tool in ["head", "ln", "sort", "env", "timeout", "date"]:
      let pkg = findPackage(tool)
      check pkg.nixProvisioning.len == 1
      check pkg.nixProvisioning[0].selector == "nixpkgs#coreutils"
      check pkg.nixProvisioning[0].executablePath == "bin/" & tool

  test "Git for Windows tools carry a pinned Windows arm":
    # A Windows recipe that `uses:` one of these resolves it from the host
    # PATH in path mode, and otherwise from the host archive; with no Windows
    # arm there was no archive, so a host without Git's `usr/bin` on PATH
    # failed tool resolution ("dirname requested by uses \"dirname\" was not
    # found in PATH"). Versions are those the archive's own binaries report.
    const PortableGitSha =
      "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"
    let expected = {"dirname": "8.32", "basename": "8.32", "readlink": "8.32",
      "head": "8.32", "tail": "8.32", "cat": "8.32", "ls": "8.32",
      "od": "8.32", "tr": "8.32", "wc": "8.32", "cut": "8.32",
      "uname": "8.32", "ln": "8.32", "sort": "8.32", "tee": "8.32", "true": "8.32",
      "mktemp": "8.32", "env": "8.32", "timeout": "8.32", "date": "8.32",
      "grep": "3.0", "cmp": "3.12", "diff": "3.12"}
    for (tool, wanted) in expected:
      checkpoint tool
      let pkg = findPackage(tool)
      let windows = pkg.tarballProvisioning.filterIt(it.os == "windows")
      require windows.len == 1
      check windows[0].cpu == "x86_64"
      check windows[0].sha256 == PortableGitSha
      check windows[0].archiveType == "7z.exe"
      check windows[0].executablePath == "usr/bin/" & tool & ".exe"
      check windows[0].detail.version == wanted
      require pkg.scoopProvisioning.len == 1
      check pkg.scoopProvisioning[0].app == "git"
      check pkg.scoopProvisioning[0].executablePath ==
        "usr/bin/" & tool & ".exe"
      # The Nix arm is unchanged.
      check pkg.nixProvisioning.len == 1
