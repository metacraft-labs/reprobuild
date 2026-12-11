## B1: what `lower(...)` and `serializeForReproCheck(...)` promise.
##
## `t_b1_dsl_lowering.nim` checks the sample fixture's graph. This file
## pins the properties the lowering pass documents for every config:
## the graph does not depend on the ORDER entries are declared in, the
## serialization renders payload keys alphabetically, duplicate keys
## resolve last-write-wins, edge ids stay unique, an `/etc` skeleton is
## emitted whenever there is a kernel cmdline to render, and the two
## lookup helpers return what their names say.

import std/[algorithm, options, os, strutils, tables, tempfiles, unittest]

import repro_system_apply

const VirtualPath = "/virtual/configuration.nim"

proc parseSrc(body: string): SystemConfig =
  parseSystemConfigSource(VirtualPath, body)

proc payloadOf(g: BuildGraph; kind: BuildEdgeKind): Table[string, string] =
  let es = g.edgeOfKind(kind)
  doAssert es.len == 1, $kind & " edges: " & $es.len
  es[0].payload

suite "B1 lowering: declaration order does not change the graph":

  # Kernel and packages sit on the same lines in both configs (their
  # payloads record the source line); everything after them is
  # permuted: users, a user's groups, services, mounts, mount options.
  const First = """
system s:
  kernel = k
  packages = [ coreutils ]
  users:
    user "zoe":
      shell = bash
      groups = ["wheel", "audio"]
    user "adam":
      shell = bash
  services:
    enable "z.service"
    disable "a.service"
  mounts:
    mount "/var", source = "LABEL=var", fstype = "ext4", options = "noatime,nodev"
    mount "/", source = "LABEL=root", fstype = "ext4"
"""
  const Second = """
system s:
  kernel = k
  packages = [ coreutils ]
  users:
    user "adam":
      shell = bash
    user "zoe":
      shell = bash
      groups = ["audio", "wheel"]
  services:
    disable "a.service"
    enable "z.service"
  mounts:
    mount "/", source = "LABEL=root", fstype = "ext4"
    mount "/var", source = "LABEL=var", fstype = "ext4", options = "nodev,noatime"
"""

  test "the whole serialized graph is byte-identical":
    check serializeForReproCheck(lower(parseSrc(First))) ==
      serializeForReproCheck(lower(parseSrc(Second)))

  test "units, users, groups, mounts and options are each rendered sorted":
    let g = lower(parseSrc(First))
    check g.payloadOf(bekUnitGraphSnapshot)["units"] ==
      "a.service=disabled;z.service=enabled"
    let etc = g.payloadOf(bekEtcSkeleton)
    check etc["users"] == "adam||bash|||;zoe||bash||audio,wheel|"
    check etc["mounts"] ==
      "/|LABEL=root|ext4|defaults|0|0;/var|LABEL=var|ext4|noatime,nodev|0|0"

suite "B1 lowering: serialization and lookups":

  test "payload keys are serialized in alphabetical order":
    let cfg = parseSrc("""
system s:
  kernel = k
  kernel_cmdline = ["rw"]
  packages = [ package(apt, "git", snapshot = "debian/bookworm/20260601T000000Z") ]
  users:
    user "root":
      shell = bash
  services:
    enable "a.service"
""")
    let text = serializeForReproCheck(lower(cfg))
    var blocks: seq[seq[string]]
    for ln in text.split('\n'):
      if ln.len == 0: continue
      if ln.startsWith("  "):
        blocks[^1].add ln.strip().split('=')[0]
      else:
        blocks.add @[]
    check blocks.len == 5
    for keys in blocks:
      check keys.len > 1
      check keys == keys.sorted()

  test "findEdge matches on the primary key, not just the kind":
    let g = lower(parseSrc("system s:\n  packages = [ awk, bash, curl ]\n"))
    let i = g.findEdge(bekPackageFromSource, "bash")
    check i >= 0
    check g.edges[i].primaryKey == "bash"
    check g.findEdge(bekPackageFromSource, "zsh") == -1

  test "edgeOfKind returns exactly the edges of that kind":
    let g = lower(parseSrc("""
system s:
  kernel = k
  packages = [ awk, bash, package("blob") ]
"""))
    let fromSource = g.edgeOfKind(bekPackageFromSource)
    check fromSource.len == 2
    for e in fromSource:
      check e.kind == bekPackageFromSource
    check g.edgeOfKind(bekPackageStandalone).len == 1
    check g.edgeOfKind(bekKernel).len == 1

  test "edge ids stay unique for package names that differ only by punctuation":
    let g = lower(parseSrc("""
system s:
  packages = [ package("a/b"), package("ab") ]
"""))
    check g.len == 2
    check g.edges[0].edgeId != g.edges[1].edgeId

suite "B1 lowering: duplicates and the etc skeleton":

  test "a parent's package redeclaration replaces the import's (last write wins)":
    let dir = createTempDir("b1-lowering-", "-dup")
    writeFile(dir / "mod.nim", "system m:\n  packages = [ git ]\n")
    let parent = dir / "configuration.nim"
    writeFile(parent, """
system p:
  imports:
    "./mod.nim"
  packages = [ package(apt, "git", snapshot = "debian/bookworm/20260601T000000Z") ]
""")
    let g = lower(parseSystemConfigFile(parent))
    check g.edgeOfKind(bekPackageFromSource).len == 0
    let fgn = g.edgeOfKind(bekPackageForeignBundle)
    check fgn.len == 1
    check fgn[0].primaryKey == "git"
    check fgn[0].payload["snapshot"] == "debian/bookworm/20260601T000000Z"
    removeDir(dir)

  test "duplicate users and services handed to lower() resolve to the last one":
    let cfg = initSystemConfig("s")
    cfg.users = @[User(name: "bob", shell: "sh"), User(name: "bob", shell: "zsh")]
    cfg.services = @[ServiceState(unit: "a.service", state: svsEnabled),
                     ServiceState(unit: "a.service", state: svsMasked)]
    let g = lower(cfg)
    let units = g.payloadOf(bekUnitGraphSnapshot)
    check units["units"] == "a.service=masked"
    check units["count"] == "1"
    # The skeleton record for `bob` is the LAST declaration's.
    let users = g.payloadOf(bekEtcSkeleton)["users"]
    check "bob||zsh|||" in users
    check "bob||sh|" notin users

  test "a config whose only /etc input is the kernel cmdline still gets a skeleton":
    let g = lower(parseSrc("system s:\n  kernel_cmdline = [\"rw\", \"quiet\"]\n"))
    check g.payloadOf(bekKernelCmdline)["parts"] == "rw quiet"
    let etc = g.payloadOf(bekEtcSkeleton)
    check etc["userCount"] == "0"
    check etc["mountCount"] == "0"

  test "the uid is part of a user's skeleton record":
    let cfg = initSystemConfig("s")
    cfg.users = @[User(name: "bob", shell: "sh", uid: some(1000))]
    check lower(cfg).payloadOf(bekEtcSkeleton)["users"] == "bob|1000|sh|||"
