## B1: the configuration DSL's documented surface, case by case.
##
## `t_b1_dsl_parse.nim` covers the sample fixture and the headline error
## classes. This file pins the rest of what `docs/reproos-config-dsl.md`
## promises about individual forms: string literals and comments, the
## identifier grammar, Tier 2/3 package arguments, every `mount` and
## `user` field, the three service verbs, unit-name validation, the
## top-level header rules, the merge rule for `imports:` whatever the
## order of the parent's own declarations, and the fields each
## structured diagnostic carries.

import std/[options, os, strutils, tables, tempfiles, unittest]

import repro_system_apply

proc parseSrc(body: string): SystemConfig =
  parseSystemConfigSource("/virtual/configuration.nim", body)

proc writeModule(dir, name, body: string): string =
  result = dir / name
  writeFile(result, body)

suite "B1 DSL surface: literals, comments, identifiers":

  test "a `#` inside a quoted value is data, not a comment":
    let cfg = parseSrc("""
system s:
  users:
    user "a#b":
      shell = bash
      password_hash = "$y$j9T$abc#def"  # a real trailing comment
""")
    check cfg.users.len == 1
    check cfg.users[0].name == "a#b"
    check cfg.users[0].passwordHash == "$y$j9T$abc#def"

  test "escaped quote and escaped backslash decode inside string literals":
    let cfg = parseSrc("""
system s:
  users:
    user "u":
      shell = bash
      password_hash = "a\"b\\c"
""")
    check cfg.users[0].passwordHash == "a\"b\\c"

  test "identifiers may contain digits after the first character":
    let cfg = parseSrc("""
system s:
  kernel = linux6
  packages = [ python3, lib2to3 ]
""")
    check cfg.kernel.name == "linux6"
    check cfg.packages.len == 2
    check cfg.packages[0].name == "python3"
    check cfg.packages[1].name == "lib2to3"

  test "the kernel records the 1-based line it was declared on":
    let cfg = parseSrc("system s:\n\n  kernel = k\n")
    check cfg.kernel.sourceLine == 3

suite "B1 DSL surface: packages":

  test "package(\"<name>\") is a Tier 2 standalone binary":
    let cfg = parseSrc("""
system s:
  packages = [ package("blob-name") ]
""")
    check cfg.packages.len == 1
    check cfg.packages[0].name == "blob-name"
    check cfg.packages[0].tier == ptStandaloneBinary

  test "a snapshot with only two segments is malformed":
    expect EMalformedSnapshot:
      discard parseSrc("""
system s:
  packages = [ package(apt, "git", snapshot = "debian/bookworm") ]
""")

  test "a snapshot with an empty segment is malformed":
    expect EMalformedSnapshot:
      discard parseSrc("""
system s:
  packages = [ package(apt, "git", snapshot = "debian//20260601T000000Z") ]
""")

  test "a Tier 3 package without a snapshot reports the missing field":
    var raised = false
    try:
      discard parseSrc("""
system s:
  packages = [ package(dnf, "git") ]
""")
    except EMissingRequiredField as e:
      raised = true
      check e.section == "package"
      check e.key == "git"
      check e.field == "snapshot"
    check raised

suite "B1 DSL surface: mounts":

  test "every mount field is parsed; empty option items are dropped":
    let cfg = parseSrc("""
system s:
  mounts:
    mount "/data", source = "/dev/vdb", fstype = "xfs", options = "noatime,,nodev", dump = 1, pass = 2
""")
    check cfg.mounts.len == 1
    let m = cfg.mounts[0]
    check m.mountPoint == "/data"
    check m.source == "/dev/vdb"
    check m.fstype == "xfs"
    check m.options == @["noatime", "nodev"]
    check m.dump == 1
    check m.pass == 2

  test "a mount without fstype reports the missing field by name":
    var raised = false
    try:
      discard parseSrc("""
system s:
  mounts:
    mount "/data", source = "/dev/vdb"
""")
    except EMissingRequiredField as e:
      raised = true
      check e.section == "mount"
      check e.key == "/data"
      check e.field == "fstype"
      check e.line == 3
    check raised

suite "B1 DSL surface: users and services":

  test "every user field is parsed":
    let cfg = parseSrc("""
system s:
  users:
    user "bob":
      shell = zsh
      uid = 1000
      groups = ["wheel", "audio"]
      home_dir = "/srv/bob"
""")
    check cfg.users.len == 1
    let u = cfg.users[0]
    check u.shell == "zsh"
    check u.uid == some(1000)
    check u.groups == @["wheel", "audio"]
    check u.homeDir == "/srv/bob"

  test "enable / disable / mask map to their own states":
    let cfg = parseSrc("""
system s:
  services:
    enable "a.service"
    disable "b.socket"
    mask "c.timer"
""")
    check cfg.services.len == 3
    check cfg.services[0].state == svsEnabled
    check cfg.services[1].state == svsDisabled
    check cfg.services[2].state == svsMasked

  test "a unit name that is only a suffix is rejected":
    expect EUnknownService:
      discard parseSrc("system s:\n  services:\n    enable \".service\"\n")

  test "a template unit needs a name before the `@`":
    expect EUnknownService:
      discard parseSrc("system s:\n  services:\n    enable \"@tty1.service\"\n")
    # The documented template forms stay accepted.
    let cfg = parseSrc("""
system s:
  services:
    enable "getty@.service"
    enable "serial-getty@ttyS0.service"
""")
    check cfg.services.len == 2

suite "B1 DSL surface: the top-level header":

  test "a second `system` header is rejected at its own line":
    var raised = false
    try:
      discard parseSrc("system a:\n  kernel = k\n\nsystem b:\n  kernel = j\n")
    except EUnstructured as e:
      raised = true
      check e.line == 4
    check raised

  test "`import`, `from` and `include` lines above the header are tolerated":
    let cfg = parseSrc("""
import std/os
from std/strutils import nil
include something

system s:
  kernel = k
""")
    check cfg.name == "s"
    check cfg.kernel.name == "k"

  test "a section keyword followed by more letters is not that section":
    expect EUnstructured:
      discard parseSrc("""
system s:
  servicesExtra:
    enable "a.service"
""")

suite "B1 DSL surface: imports keep the parent's declarations wherever they sit":

  test "parent redeclarations of a service and a mount replace the import's":
    let dir = createTempDir("b1-surface-", "-override")
    discard writeModule(dir, "mod.nim", """
system m:
  services:
    enable "x.service"
  mounts:
    mount "/srv", source = "LABEL=old", fstype = "ext4"
""")
    let parent = writeModule(dir, "configuration.nim", """
system p:
  imports:
    "./mod.nim"
  services:
    mask "x.service"
  mounts:
    mount "/srv", source = "LABEL=new", fstype = "xfs"
""")
    let cfg = parseSystemConfigFile(parent)
    check cfg.services.len == 1
    check cfg.services[0].state == svsMasked
    check cfg.mounts.len == 1
    check cfg.mounts[0].source == "LABEL=new"
    check cfg.mounts[0].fstype == "xfs"
    removeDir(dir)

  test "kernel, cmdline, packages and services declared BEFORE `imports:` still win":
    let dir = createTempDir("b1-surface-", "-before")
    discard writeModule(dir, "mod.nim", """
system m:
  kernel = childKernel
  kernel_cmdline = ["child"]
  packages = [ git ]
  services:
    enable "x.service"
""")
    let parent = writeModule(dir, "configuration.nim", """
system p:
  kernel = parentKernel
  kernel_cmdline = ["parent"]
  packages = [ package(apt, "git", snapshot = "debian/bookworm/20260601T000000Z") ]
  services:
    disable "x.service"
  imports:
    "./mod.nim"
""")
    let cfg = parseSystemConfigFile(parent)
    check cfg.kernel.name == "parentKernel"
    check cfg.kernelCmdline.parts == @["parent"]
    check cfg.packages.len == 1
    check cfg.packages[0].tier == ptForeignBundle
    check cfg.services.len == 1
    check cfg.services[0].state == svsDisabled
    # And the lowered graph agrees.
    let g = lower(cfg)
    check g.edgeOfKind(bekPackageForeignBundle).len == 1
    check g.edgeOfKind(bekPackageFromSource).len == 0
    check g.edgeOfKind(bekUnitGraphSnapshot)[0].payload["units"] ==
      "x.service=disabled"
    removeDir(dir)

suite "B1 DSL surface: diagnostics carry their documented fields":

  test "a circular import reports the whole stack, closing on the repeated file":
    let dir = createTempDir("b1-surface-", "-cycle")
    let a = writeModule(dir, "a.nim", "system a:\n  imports:\n    \"./b.nim\"\n")
    let b = writeModule(dir, "b.nim", "system b:\n  imports:\n    \"./a.nim\"\n")
    var raised = false
    try:
      discard parseSystemConfigFile(a)
    except ECircularImport as e:
      raised = true
      check e.cycle == @[absolutePath(a), absolutePath(b), absolutePath(a)]
      check (absolutePath(a) & " -> " & absolutePath(b)) in e.msg
    check raised
    removeDir(dir)

  test "a missing import reports the literal path and the resolved path":
    let dir = createTempDir("b1-surface-", "-missing")
    let parent = writeModule(dir, "configuration.nim",
      "system p:\n  imports:\n    \"./nope.nim\"\n")
    var raised = false
    try:
      discard parseSystemConfigFile(parent)
    except EImportNotFound as e:
      raised = true
      check e.importPath == "./nope.nim"
      check e.resolvedPath == absolutePath(dir / "nope.nim")
    check raised
    removeDir(dir)

  test "an unstructured diagnostic without a column omits it from the message":
    var raised = false
    try:
      raiseUnstructured("/x/configuration.nim", 3, 0, "'foo'", "bar")
    except EUnstructured as e:
      raised = true
      check e.msg == "unstructured config at /x/configuration.nim:3 - saw 'foo'; expected bar"
      check e.line == 3
      check e.column == 0
    check raised

  test "an unknown generation lists the known ones comma-separated":
    var raised = false
    try:
      raiseUnknownGeneration(4, @[1, 2, 3])
    except EUnknownGeneration as e:
      raised = true
      check e.msg == "generation 4 is not recorded (known: 1, 2, 3)"
      check e.generationNumber == 4
      check e.known == @[1, 2, 3]
    check raised
