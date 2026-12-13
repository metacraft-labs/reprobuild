## The `linux.addOnTool` launcher link leaves with the last tool
## (ReproOS-Add-On-Mode.md §4.1, §4.4, §13 decision 204: the link was in no
## ledger and nothing removed it, so it outlived the last tool).
##
## * a switch committing a generation that declares no tool -- generation
##   0's shape, which a rollback to generation 0 commits -- removes the link
##   (`convergeLauncherLink`, called by `runAddonApply` after every
##   committed switch); one that still declares a tool keeps it;
## * the removal is `unlink(2)` of the link itself: a dangling link goes, a
##   link to the launcher or to a directory goes and its target stays;
## * a regular file or a directory at the path is refused and left as it
##   is;
## * the link is in no ledger record and no digest, before or after;
## * uninstall's `/etc/repro` sweep removes it while keeping a pre-bootstrap
##   input beside it.
##
## * a switch that removes the tool directory removes the link with it when
##   the link is all that is left there, so neither the directory nor its
##   ledger record outlives the last tool; any other entry keeps both.
##
## At reprobuild d6f04a2843 (the code rpi2 runs) nothing removed the link:
## the falsifying build `launcher-link-kept-without-tools` restores that.
## The falsifying build `launcher-link-blocks-tool-dir` lets the link keep
## the directory.
##
## MOCK JUSTIFICATION. None: the link, its targets and the occupants are
## real inodes in a temporary directory; the link path is the only thing
## the test changes (the real one is under `/etc/repro/bin`, root's).

import std/[os, strutils, tempfiles, unittest]

import repro_elevation/posix_system_driver
import repro_addon/addon_apply
import repro_addon/ledger
import repro_addon/uninstall

let dir = createTempDir("t_addon_launcher_link_", "")

proc fresh(name: string): string =
  result = dir / name
  createDir(result)

proc toolLedger(): Ledger =
  ## A generation with one tool: its wrapper and launcher manifest.
  Ledger(generation: "gen-tool", entries: @[
    LedgerEntry(class: lcEtcFile, path: addOnToolWrapperPath("ipmitool"),
      resource: "addOnTool:ipmitool", sha256: "a".repeat(64), mode: "0755",
      owner: "0:0", form: "copy"),
    LedgerEntry(class: lcEtcFile, path: addOnToolManifestPath("ipmitool"),
      resource: "addOnTool:ipmitool", sha256: "b".repeat(64), mode: "0644",
      owner: "0:0", form: "copy")])

proc gen0Ledger(): Ledger =
  ## Generation 0's shape: the add-on's roots and its own objects, no tool
  ## (a rollback to generation 0 commits this ledger again). The bin
  ## directory a tool once created may still be recorded.
  Ledger(generation: "gen-0", entries: @[
    LedgerEntry(class: lcRoot, path: "/etc/repro", mode: "0755",
                owner: "0:0", kindHint: "dir"),
    LedgerEntry(class: lcEtcFile, path: "/etc/repro/caches.conf",
      sha256: "c".repeat(64), mode: "0644", owner: "0:0", form: "copy"),
    LedgerEntry(class: lcDir, path: AddOnToolDir, mode: "0755",
                owner: "0:0")])

suite "the tool directory goes with the last tool":
  proc toolDirWith(name: string; extra = ""): tuple[bin, link: string] =
    ## A tool directory holding only the launcher link (dangling, as after
    ## the engine install moved), plus ``extra`` when given.
    let bin = fresh(name) / "bin"
    createDir(bin)
    let link = bin / ".reprobuild-sandbox-launcher"
    createSymlink("/nonexistent/reprobuild-sandbox-launcher", link)
    if extra.len > 0: writeFile(bin / extra, "#!/bin/sh\n")
    (bin, link)

  test "a directory holding only the link is removed with it":
    let (bin, link) = toolDirWith("only-link")
    removeEmptyDirs(@[LedgerEntry(class: lcDir, path: bin)], bin, link)
    check not symlinkExists(link)
    check not dirExists(bin)

  test "a directory that still holds a wrapper keeps the link and itself":
    let (bin, link) = toolDirWith("with-wrapper", "ipmitool")
    removeEmptyDirs(@[LedgerEntry(class: lcDir, path: bin)], bin, link)
    check symlinkExists(link)
    check fileExists(bin / "ipmitool")

  test "another directory is never touched for the link":
    let (bin, link) = toolDirWith("other-dir")
    check releaseLauncherLinkIn(bin, toolDir = dir / "elsewhere",
                                linkPath = link) == ""
    check symlinkExists(link)

suite "the launcher link is removed only as a link":
  test "a dangling link is removed":
    let d = fresh("dangling")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink(d / "no-such-launcher", link)
    check unlinkAddOnToolLauncherLink(link) == llrUnlinked
    check not symlinkExists(link)

  test "a link to the launcher is removed and the launcher stays":
    let d = fresh("live")
    let launcher = d / "reprobuild-sandbox-launcher"
    writeFile(launcher, "#!/bin/sh\nlauncher\n")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink(launcher, link)
    check unlinkAddOnToolLauncherLink(link) == llrUnlinked
    check not symlinkExists(link)
    check readFile(launcher) == "#!/bin/sh\nlauncher\n"

  test "a link to a directory is removed and the directory stays whole":
    let d = fresh("todir")
    createDir(d / "target")
    writeFile(d / "target/keep", "kept\n")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink(d / "target", link)
    check unlinkAddOnToolLauncherLink(link) == llrUnlinked
    check not symlinkExists(link)
    check readFile(d / "target/keep") == "kept\n"

  test "a stale file at the aside name is left as it is":
    # A run that died between the rename and the unlink leaves its aside
    # name behind; the next removal takes another name, never that file.
    let d = fresh("stale-aside")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink("/nonexistent/launcher", link)
    let stale = d / (".repro-launcher-unlink." & $getCurrentProcessId())
    writeFile(stale, "operator's\n")
    check unlinkAddOnToolLauncherLink(link) == llrUnlinked
    check not symlinkExists(link)
    check readFile(stale) == "operator's\n"

  test "a regular file at the path is refused and left in place":
    let d = fresh("regular")
    let p = d / ".reprobuild-sandbox-launcher"
    writeFile(p, "an operator's file\n")
    expect LauncherLinkRefused:
      discard unlinkAddOnToolLauncherLink(p)
    check readFile(p) == "an operator's file\n"

  test "a directory at the path is refused and left in place":
    let d = fresh("directory")
    let p = d / ".reprobuild-sandbox-launcher"
    createDir(p)
    writeFile(p / "inside", "x")
    expect LauncherLinkRefused:
      discard unlinkAddOnToolLauncherLink(p)
    check dirExists(p) and fileExists(p / "inside")

  test "nothing at the path is nothing to do":
    let d = fresh("absent")
    check unlinkAddOnToolLauncherLink(d / ".reprobuild-sandbox-launcher") ==
      llrAbsent

suite "a committed generation without a tool leaves no launcher link":
  test "a generation that still declares a tool keeps the link":
    let d = fresh("keeps")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink(d / "launcher", link)
    check ledgerHoldsAddOnTool(toolLedger())
    check convergeLauncherLink(toolLedger(), link) == ""
    check symlinkExists(link)

  test "the last tool leaving removes the link":
    let d = fresh("removed")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink(d / "launcher", link)
    let none = Ledger(generation: "gen-none", entries: @[
      LedgerEntry(class: lcEtcFile, path: "/etc/repro/caches.conf",
        sha256: "c".repeat(64), mode: "0644", owner: "0:0", form: "copy")])
    check not ledgerHoldsAddOnTool(none)
    let said = convergeLauncherLink(none, link)
    check said.startsWith("removed " & link)
    check "gen-none" in said
    check not symlinkExists(link)

  test "a rollback to generation 0 removes a dangling link":
    let d = fresh("gen0")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink("/usr/local/repro.gone/bin/reprobuild-sandbox-launcher", link)
    check not ledgerHoldsAddOnTool(gen0Ledger())
    check convergeLauncherLink(gen0Ledger(), link).startsWith("removed ")
    check not symlinkExists(link)
    # Converging again is a no-op.
    check convergeLauncherLink(gen0Ledger(), link) == ""

  test "a regular file in its place is reported as refused, not removed":
    let d = fresh("refused")
    let p = d / ".reprobuild-sandbox-launcher"
    writeFile(p, "mine\n")
    let said = convergeLauncherLink(gen0Ledger(), p)
    check said.startsWith("refused: ")
    check "a regular file" in said
    check readFile(p) == "mine\n"

  test "the link is in no ledger record and no digest":
    let tool = toolLedger()
    let before = render(tool)
    for l in [tool, gen0Ledger()]:
      for e in l.entries: check e.path != AddOnToolLauncherLink
      for r in expectedRecords(l): check r.key != AddOnToolLauncherLink
    for x in expectedDelta(tool, gen0Ledger()):
      check x.key != AddOnToolLauncherLink
    let d = fresh("ledger")
    let link = d / ".reprobuild-sandbox-launcher"
    createSymlink(d / "launcher", link)
    discard convergeLauncherLink(gen0Ledger(), link)
    check render(tool) == before
    # The tool's digests: the desired text names the link by its fixed
    # path in the wrapper, never its target, and the observed text carries
    # a path-free sentinel for a missing link.
    let wrapper = renderAddOnToolWrapper(addOnToolManifestPath("ipmitool"))
    let manifest = renderAddOnToolManifest("/repro/store/x-ipmitool",
                                           "/usr/bin/ipmitool")
    check addOnToolObservedDigestText(wrapper, manifest, true, true) ==
      addOnToolDigestText(wrapper, manifest)
    check addOnToolObservedDigestText(wrapper, manifest, true, false) ==
      "launcher-link-dangling\n" & addOnToolDigestText(wrapper, manifest)
    check "reprobuild-sandbox-launcher\n" notin
      addOnToolDigestText(wrapper, manifest).replace(AddOnToolLauncherLink, "")

suite "uninstall":
  test "the /etc/repro sweep removes the link and keeps a pre-bootstrap input":
    let etc = fresh("etc-repro")
    createDir(etc / "bin")
    writeFile(etc / "deploy-manifest-allowed-signers", "input\n")
    let launcher = dir / "installed-launcher"
    writeFile(launcher, "launcher\n")
    createSymlink(launcher, etc / "bin/.reprobuild-sandbox-launcher")
    keepingRemoval(etc, @[etc / "deploy-manifest-allowed-signers"], "etc")
    check not symlinkExists(etc / "bin/.reprobuild-sandbox-launcher")
    check readFile(etc / "deploy-manifest-allowed-signers") == "input\n"
    check readFile(launcher) == "launcher\n"

removeDir(dir)
