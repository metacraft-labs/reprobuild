## B2: the plan step and the recorded manifest, without a state dir.
##
## `planTransitions` is documented as a deterministic, ordered diff
## keyed by record: users are single-record replace, a package's tier,
## distro or snapshot change is one `stChanged` with a detail naming
## what moved, the kernel cmdline is compared per position. The
## manifest text is documented as deterministic and as the round-trip
## input of `parseManifest`. This file checks each of those properties
## on small configs built for the purpose.

import std/[options, os, unittest]

import repro_system_apply

const
  VirtualPath = "/virtual/configuration.nim"
  SampleConfigPath =
    currentSourcePath.parentDir.parentDir.parentDir.parentDir /
      "recipes" / "reproos-sample-config" / "configuration.nim"

proc parseSrc(body: string): SystemConfig =
  parseSystemConfigSource(VirtualPath, body)

proc manifestOf(cfg: SystemConfig; gen = 1;
                ts: int64 = 1_700_000_000): SystemConfigManifest =
  var ctx: ApplyContext
  ctx.options.activationTimestamp = ts
  ctx.nextGenerationNumber = gen
  buildDesiredManifest(cfg, ctx)

proc plan(before, after: string): seq[SystemTransition] =
  planTransitions(manifestOf(parseSrc(before)), parseSrc(after)).transitions

proc only(ts: seq[SystemTransition]; category: string): seq[SystemTransition] =
  for t in ts:
    if t.category == category: result.add t

suite "B2 plan: what is and is not a change":

  test "re-planning a config against its own manifest is empty":
    let cfg = parseSystemConfigFile(SampleConfigPath)
    check planTransitions(manifestOf(cfg), cfg).transitions.len == 0

  test "reordering a user's groups is not a change":
    let ts = plan("""
system s:
  users:
    user "bob":
      shell = bash
      groups = ["wheel", "audio"]
""", """
system s:
  users:
    user "bob":
      shell = bash
      groups = ["audio", "wheel"]
""")
    check ts.len == 0

  test "removing the kernel is a removal keyed by the old kernel":
    let ts = plan("system s:\n  kernel = oldK\n  packages = [ a ]\n",
                  "system s:\n  packages = [ a ]\n")
    check ts.len == 1
    check ts[0].category == "kernel"
    check ts[0].kind == stRemoved
    check ts[0].key == "oldK"
    check ts[0].before == "kernel=oldK"
    check ts[0].after == ""

  test "a cmdline change names only the positions that changed":
    let ts = plan("system s:\n  kernel_cmdline = [\"a\", \"b\", \"c\"]\n",
                  "system s:\n  kernel_cmdline = [\"a\", \"x\", \"c\"]\n")
    check ts.len == 1
    check ts[0].kind == stChanged
    check ts[0].detail == "[1] 'b' -> 'x'"
    check ts[0].before == "a | b | c"
    check ts[0].after == "a | x | c"

  test "a snapshot-only package change is a change with a snapshot detail":
    let ts = plan("""
system s:
  packages = [ package(apt, "git", snapshot = "debian/bookworm/20260601T000000Z") ]
""", """
system s:
  packages = [ package(apt, "git", snapshot = "debian/bookworm/20260701T000000Z") ]
""")
    check ts.len == 1
    check ts[0].kind == stChanged
    check ts[0].key == "git"
    check ts[0].detail ==
      "snapshot changed: debian/bookworm/20260601T000000Z -> debian/bookworm/20260701T000000Z"

  test "a service state change is a change naming both states":
    let ts = plan("system s:\n  services:\n    enable \"a.service\"\n",
                  "system s:\n  services:\n    mask \"a.service\"\n")
    check ts.len == 1
    check ts[0].category == "service"
    check ts[0].kind == stChanged
    check ts[0].detail == "state changed: enabled -> masked"

  test "changing a mount's source, dump or pass is each a mount change":
    const Base = "system s:\n  mounts:\n    mount \"/d\", source = \"A\", fstype = \"xfs\""
    for changed in [
        "system s:\n  mounts:\n    mount \"/d\", source = \"B\", fstype = \"xfs\"",
        Base & ", dump = 1",
        Base & ", pass = 2"]:
      let ts = plan(Base & "\n", changed & "\n")
      check ts.len == 1
      check ts.only("mount").len == 1
      check ts[0].kind == stChanged
      check ts[0].key == "/d"

  test "changing a user's shell or home is one user change":
    const Base = "system s:\n  users:\n    user \"bob\":\n      shell = bash\n"
    for changed in [
        "system s:\n  users:\n    user \"bob\":\n      shell = zsh\n",
        Base & "      home_dir = \"/srv/bob\"\n"]:
      let ts = plan(Base, changed)
      check ts.len == 1
      check ts[0].category == "user"
      check ts[0].kind == stChanged
      check ts[0].detail == "user redeclared"

  test "transitions within a category are ordered by key":
    let ts = plan("system s:\n  kernel = k\n", """
system s:
  kernel = k
  packages = [ zsh, awk, mawk ]
  users:
    user "zed":
      shell = zsh
    user "amy":
      shell = zsh
  services:
    enable "z.service"
    enable "a.service"
""")
    var pkgs, users, svcs: seq[string]
    for t in ts.only("package"): pkgs.add t.key
    for t in ts.only("user"): users.add t.key
    for t in ts.only("service"): svcs.add t.key
    check pkgs == @["awk", "mawk", "zsh"]
    check users == @["amy", "zed"]
    check svcs == @["a.service", "z.service"]

suite "B2 manifest: equivalence, determinism and round-trip":

  test "a tier flip under the same name is not an equivalent manifest":
    let a = manifestOf(parseSrc("system s:\n  packages = [ git ]\n"))
    let b = manifestOf(parseSrc("""
system s:
  packages = [ package(apt, "git", snapshot = "debian/bookworm/20260601T000000Z") ]
"""))
    check not manifestsAreEquivalent(a, b)
    # Timestamps and generation numbers alone never break equivalence.
    let a2 = manifestOf(parseSrc("system s:\n  packages = [ git ]\n"),
                        gen = 9, ts = 1_800_000_000)
    check manifestsAreEquivalent(a, a2)

  test "the manifest text does not depend on user declaration order":
    let a = manifestOf(parseSrc("""
system s:
  users:
    user "zoe":
      shell = bash
    user "adam":
      shell = bash
"""))
    let b = manifestOf(parseSrc("""
system s:
  users:
    user "adam":
      shell = bash
    user "zoe":
      shell = bash
"""))
    check serializeManifest(a) == serializeManifest(b)

  test "every record field survives serializeManifest -> parseManifest":
    let m = SystemConfigManifest(generationNumber: 3,
      activationTimestamp: 5, activationTimeIso: "1970-01-01T00:00:05Z",
      kernel: KernelRef(name: "k"),
      kernelCmdline: KernelCmdline(parts: @["rw", "quiet"]),
      packages: @[PackageRef(tier: ptStandaloneBinary, name: "blob"),
                  PackageRef(tier: ptFromSource, name: "coreutils")],
      users: @[User(name: "bob", shell: "zsh", uid: some(1000),
                    homeDir: "/srv/bob", groups: @["audio", "wheel"],
                    passwordHash: "h")],
      services: @[ServiceState(unit: "a.service", state: svsMasked),
                  ServiceState(unit: "b.service", state: svsDisabled)],
      mounts: @[MountEntry(mountPoint: "/", source: "LABEL=r", fstype: "ext4"),
                MountEntry(mountPoint: "/d", source: "/dev/vdb", fstype: "xfs",
                           options: @["noatime"], dump: 1, pass: 2)])
    let r = parseManifest(serializeManifest(m))
    check r.generationNumber == 3
    check r.kernelCmdline.parts == @["rw", "quiet"]
    check r.packages.len == 2
    check r.packages[0].name == "blob"
    check r.packages[0].tier == ptStandaloneBinary
    check r.packages[1].tier == ptFromSource
    check r.users.len == 1
    check r.users[0].uid == some(1000)
    check r.users[0].homeDir == "/srv/bob"
    check r.users[0].groups == @["audio", "wheel"]
    check r.users[0].passwordHash == "h"
    check r.services[0].state == svsMasked
    check r.services[1].state == svsDisabled
    check r.mounts.len == 2
    check r.mounts[0].options.len == 0
    check r.mounts[1].options == @["noatime"]
    check r.mounts[1].dump == 1
    check r.mounts[1].pass == 2

  test "parseManifest ignores cmdline indices outside the declared count":
    let r = parseManifest("generation = 1\nkernel_cmdline.count = 1\n" &
      "kernel_cmdline[1] = stray\nkernel_cmdline[0] = rw\n")
    check r.kernelCmdline.parts == @["rw"]
